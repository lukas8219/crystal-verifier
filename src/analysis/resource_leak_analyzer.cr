require "digest/sha256"
require "../cir"
require "./bug_hunter"
require "./execution_context_analyzer"

module CrystalVerifier::Analysis
  # Generic CIR static analyzer for resource, file-descriptor, and fiber leaks (BUG010).
  #
  # Detects four high-signal leak patterns:
  # 1. Unbounded resource-caching `Hash(K, V).new { |h, k| ... }` default blocks.
  # 2. Non-block closeable resource allocations without `ensure ... close` or ownership
  #    transfer, and overwriting a closeable `@ivar` in a non-`initialize` method
  #    without closing the previous handle first.
  # 3. Partial-initialization resource leaks inside `initialize` or `load` when a
  #    fallible call follows an open handle without `rescue`/`ensure` cleanup.
  # 4. Unchecked `spawn` retry/wait loops in closeable classes that never check a
  #    lifecycle flag/predicate or channel `receive`/`select` close signal.
  class ResourceLeakAnalyzer
    RULE_ID = "BUG010"

    STDLIB_CLOSEABLE_TYPES = Set{
      "File", "TCPSocket", "UNIXSocket", "UDPSocket", "IPSocket", "Socket",
      "TCPServer", "UNIXServer", "IO::FileDescriptor", "HTTP::Client",
      "OpenSSL::SSL::Socket::Client", "OpenSSL::SSL::Socket::Server",
      "Compress::Gzip::Reader", "Compress::Gzip::Writer",
      "Compress::Zlib::Reader", "Compress::Zlib::Writer",
      "Compress::Deflate::Reader", "Compress::Deflate::Writer",
      "Compress::Zip::File",
    }

    SOCKET_TYPES = Set{
      "TCPSocket", "UNIXSocket", "UDPSocket", "TCPServer", "UNIXServer", "IPSocket",
    }

    EXCLUDED_RESOURCE_TYPES = Set{
      "IO::Memory", "String::Builder", "Nil", "Void", "Unknown",
    }

    EXCLUDED_STREAM_NAMES = Set{
      "STDOUT", "STDERR", "STDIN", "::STDOUT", "::STDERR", "::STDIN",
    }

    TRANSFER_CALL_NAMES = Set{
      "<<", "[]=", "push", "unshift", "add", "put", "insert", "store",
      "register", "send", "concat", "enqueue", "append",
    }

    FALLIBLE_FILE_METHODS = Set{
      "new", "open", "read", "write", "stat", "size", "touch", "rename",
      "delete", "mkdir", "mkdir_p", "copy", "truncate", "append", "fsync",
      "fdatasync", "tempfile", "info",
    }

    FALLIBLE_IO_METHODS = Set{
      "read", "write", "gets", "read_line", "read_bytes", "read_fully",
      "write_bytes", "flush", "seek", "rewind", "fsync", "fdatasync",
      "connect", "accept", "listen", "bind", "parse", "from_json",
      "from_yaml",
    }

    LIFECYCLE_IVAR_NAMES = Set{
      "@closed", "@stopped", "@running", "@terminating", "@shutdown", "@closing",
    }

    LIFECYCLE_PRED_NAMES = Set{
      "closed?", "stopped?", "running?", "terminating?", "shutdown?", "closing?",
    }

    STOP_SIGNAL_CALL_NAMES = Set{
      "receive", "receive?", "select", "closed?", "stopped?", "closing?",
    }

    SPAWN_WORK_CALL_NAMES = Set{
      "sleep", "read", "write", "gets", "read_line", "read_bytes", "read_fully",
      "accept", "connect", "reconnect", "retry", "flush", "poll", "wait",
      "fetch", "request", "get", "post", "open",
    }

    LOG_RECEIVERS = Set{"Log", "LOG", "@log", "logger", "Logger"}

    MAX_SPAWN_HELPER_DEPTH = 2

    private record OpenedResource,
      target : String,
      alloc_label : String,
      span : CIR::Span,
      aliases : Set(String)

    private record LocalAllocInfo,
      var_name : String,
      alloc_label : String,
      span : CIR::Span,
      fn_span : CIR::Span

    def initialize(
      @mod : CIR::Module,
      @exec_ctx : ExecutionContextResult? = nil,
      @repo : String = "",
      @commit : String = "",
      @root_dir : String? = nil,
      @library_mode : Bool = false,
      @include_deps : Bool = false,
      @cluster : Bool = false,
    )
      @raw = [] of BugFinding
      @types_by_name = {} of String => CIR::TypeDef
      @funcs_by_owner_name = {} of Tuple(String, String) => Array(CIR::Function)
      @closeable_types = Set(String).new
      @stoppable_types = Set(String).new
      @lifecycle_ivars_by_owner = {} of String => Set(String)
      @lifecycle_preds_by_owner = {} of String => Set(String)
      @hash_flagged_spans = Set(Tuple(String, Int32, Int32)).new
      @partial_init_flagged = Set(Tuple(String, String)).new
      @helper_alloc_cache = {} of String => String?

      index_module
    end

    def analyze : Array(BugFinding)
      @raw.clear
      @hash_flagged_spans.clear
      @partial_init_flagged.clear
      @helper_alloc_cache.clear

      exec_ctx = @exec_ctx || ExecutionContextAnalyzer.new(@mod).analyze

      @mod.functions.each do |fn|
        next if fn.id == "<main>" && fn.body.empty?
        next if skip_file?(fn.span.file)
        if !@library_mode && exec_ctx.has_closed_world_main && !exec_ctx.live_fns.includes?(fn.id)
          next
        end

        vt = collect_var_types(fn)

        # Pattern 1: Unbounded resource-caching Hash(K, V).new { |h, k| ... }
        check_hash_resource_caches(fn, fn.body, vt, assigned_target: nil)

        # Pattern 3: Partial-init resource leak in initialize / load
        if !fn.owner.empty? && fn.owner != "<main>" && fn.name.in?("initialize", "load") && class_or_struct?(fn.owner)
          check_partial_init_leaks(fn, vt)
        end

        # Pattern 2: Non-block local resource leak and non-init @ivar overwrite
        check_unclosed_allocations(fn, vt)

        # Pattern 4: Unchecked spawn retry/wait loop in closeable class
        check_unchecked_spawn_loops(fn, vt)
      end

      findings = @cluster ? cluster(@raw) : @raw.dup
      findings.sort_by! { |f| {severity_rank(f.severity), f.rule_id, f.file, f.line, f.state_root} }
      findings
    end

    # ------------------------------------------------------------------
    # Indexing & module metadata
    # ------------------------------------------------------------------

    private def index_module : Nil
      @mod.types.each do |td|
        @types_by_name[td.name] = td
      end

      @mod.functions.each do |fn|
        (@funcs_by_owner_name[{fn.owner, fn.name}] ||= [] of CIR::Function) << fn
        next if fn.owner.empty? || fn.owner == "<main>"

        if fn.name == "close"
          @closeable_types << fn.owner unless EXCLUDED_RESOURCE_TYPES.includes?(base_type(fn.owner))
        elsif fn.name == "stop"
          @stoppable_types << fn.owner
        end

        if LIFECYCLE_PRED_NAMES.includes?(fn.name)
          (@lifecycle_preds_by_owner[fn.owner] ||= Set(String).new) << fn.name
        end
      end

      @mod.types.each do |td|
        ivars = @lifecycle_ivars_by_owner[td.name] ||= Set(String).new
        td.fields.each do |f|
          norm = "@#{f.name.lstrip('@')}"
          ivars << norm if LIFECYCLE_IVAR_NAMES.includes?(norm)
        end
      end

      # Propagate closeable/stoppable status and lifecycle flags from parents.
      changed = true
      while changed
        changed = false
        @mod.types.each do |td|
          parents = td.parents
          next unless parents
          parents.each do |par|
            pbase = base_type(par)
            if (@closeable_types.includes?(pbase) || STDLIB_CLOSEABLE_TYPES.includes?(pbase)) && !EXCLUDED_RESOURCE_TYPES.includes?(base_type(td.name))
              changed = true if @closeable_types.add?(td.name)
            end
            if @stoppable_types.includes?(pbase)
              changed = true if @stoppable_types.add?(td.name)
            end
            if pivars = @lifecycle_ivars_by_owner[pbase]?
              dst = @lifecycle_ivars_by_owner[td.name] ||= Set(String).new
              pivars.each { |iv| changed = true if dst.add?(iv) }
            end
            if ppreds = @lifecycle_preds_by_owner[pbase]?
              dst = @lifecycle_preds_by_owner[td.name] ||= Set(String).new
              ppreds.each { |pr| changed = true if dst.add?(pr) }
            end
          end
        end
      end
    end

    private def class_or_struct?(owner : String) : Bool
      if td = @types_by_name[owner]?
        td.kind.in?(CIR::TypeKind::Class, CIR::TypeKind::Struct)
      else
        true
      end
    end

    private def closeable_type?(type_name : String) : Bool
      non_nil_type_members(type_name).any? do |member|
        b = base_type(member)
        !EXCLUDED_RESOURCE_TYPES.includes?(b) && (STDLIB_CLOSEABLE_TYPES.includes?(b) || @closeable_types.includes?(b))
      end
    end

    private def non_nil_type_members(type_name : String) : Array(String)
      cleaned = type_name.strip
      return [] of String if cleaned.empty? || cleaned == "Unknown"
      cleaned = cleaned[1..-2] if cleaned.starts_with?('(') && cleaned.ends_with?(')')
      cleaned.split('|').map { |p| p.strip.lstrip(':').rstrip('+') }.reject { |p| p.empty? || p == "Nil" }
    end

    private def base_type(type_name : String) : String
      t = type_name.strip.lstrip(':').rstrip('+')
      t = t.rchop(".class") if t.ends_with?(".class")
      if idx = t.index('(')
        t = t[0...idx]
      end
      t
    end

    private def skip_file?(path : String) : Bool
      return true if path.includes?("/spec/") || path.starts_with?("spec/")
      return false if @include_deps
      path.includes?("/lib/") || path.starts_with?("lib/")
    end

    private def normalize_file(path : String) : String
      if rd = @root_dir
        prefix = rd.ends_with?('/') ? rd : "#{rd}/"
        return path[prefix.size..] if path.starts_with?(prefix)
      end
      path
    end

    private def severity_rank(sev : String) : Int32
      sev == "high" ? 0 : 1
    end

    private def emit(
      severity : String,
      category : String,
      state_root : String,
      fn : CIR::Function,
      span : CIR::Span,
      message : String,
      suggested_fix : String,
    ) : Nil
      file = normalize_file(span.file)
      fp = Digest::SHA256.hexdigest("#{RULE_ID}|#{state_root}|#{fn.name}")
      @raw << BugFinding.new(
        repo: @repo,
        commit: @commit,
        fingerprint: fp,
        rule_id: RULE_ID,
        severity: severity,
        category: category,
        state_root: state_root,
        file: file,
        line: span.line,
        method: fn.name,
        message: message,
        suggested_fix: suggested_fix,
      )
    end

    private def cluster(raw : Array(BugFinding)) : Array(BugFinding)
      grouped = {} of Tuple(String, String) => Array(BugFinding)
      raw.each do |f|
        (grouped[{f.rule_id, f.state_root}] ||= [] of BugFinding) << f
      end
      out = [] of BugFinding
      grouped.each_value do |group|
        sorted = group.sort_by { |f| {severity_rank(f.severity), f.file, f.line, f.method} }
        best = sorted.first
        out << BugFinding.new(
          repo: best.repo,
          commit: best.commit,
          fingerprint: best.fingerprint,
          rule_id: best.rule_id,
          severity: best.severity,
          category: best.category,
          state_root: best.state_root,
          file: best.file,
          line: best.line,
          method: best.method,
          message: best.message,
          suggested_fix: best.suggested_fix,
          suppressed_sites_count: group.size - 1,
        )
      end
      out
    end

    # ------------------------------------------------------------------
    # Resource allocation classification
    # ------------------------------------------------------------------

    private def resource_alloc_label(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      allow_helper : Bool = false,
      depth : Int32 = 0,
    ) : String?
      return nil unless expr.kind == "call"
      # Block-form resource helpers (e.g. `File.open(path) { |f| ... }`) auto-close.
      return nil unless expr.inlined_block.nil?

      mname = expr.name || ""
      return nil if mname.empty?

      recv = expr.target
      recv_name = (recv.try(&.name) || "").lstrip(':')
      return nil if EXCLUDED_STREAM_NAMES.includes?(recv_name)
      return nil if EXCLUDED_RESOURCE_TYPES.includes?(base_type(expr.type_name))

      recv_type = (recv.try(&.type_name) || "").lstrip(':').rchop(".class")
      recv_ident = recv_name.empty? ? recv_type : recv_name

      if recv_name == "File" || recv_type == "File"
        return "File.#{mname}" if mname.in?("new", "open", "tempfile")
      end

      if SOCKET_TYPES.includes?(recv_name) || SOCKET_TYPES.includes?(recv_type)
        return "#{recv_ident}.#{mname}" if mname.in?("new", "open")
      end

      if recv_name == "Socket" || recv_type == "Socket"
        return "Socket.#{mname}" if mname.in?("new", "tcp", "unix", "udp")
      end

      if recv_name == "IO::FileDescriptor" || recv_type == "IO::FileDescriptor"
        return "IO::FileDescriptor.#{mname}" if mname.in?("new", "open", "pipe")
      end

      if recv_name == "HTTP::Client" || recv_type == "HTTP::Client"
        return "HTTP::Client.new" if mname == "new"
      end

      if recv_name.starts_with?("OpenSSL::SSL::Socket") || recv_type.starts_with?("OpenSSL::SSL::Socket")
        return "#{recv_ident}.new" if mname == "new"
      end

      if mname.in?("new", "open")
        ret_members = non_nil_type_members(expr.type_name)
        if ret_members.any? { |m| b = base_type(m); !EXCLUDED_RESOURCE_TYPES.includes?(b) && (STDLIB_CLOSEABLE_TYPES.includes?(b) || @closeable_types.includes?(b)) }
          label_owner = recv_ident.empty? ? base_type(ret_members.first) : recv_ident
          return "#{label_owner}.#{mname}"
        end
      end

      if allow_helper && depth < 1
        ret_members = non_nil_type_members(expr.type_name)
        if ret_members.empty? || ret_members.any? { |m| b = base_type(m); !EXCLUDED_RESOURCE_TYPES.includes?(b) && (STDLIB_CLOSEABLE_TYPES.includes?(b) || @closeable_types.includes?(b)) }
          callees = resolve_simple_callees(fn, expr, vt)
          callees.each do |callee|
            next if callee.id == fn.id
            if label = helper_allocates_resource?(callee)
              return label
            end
          end
        end
      end

      nil
    end

    private def helper_allocates_resource?(callee : CIR::Function) : String?
      return @helper_alloc_cache[callee.id] if @helper_alloc_cache.has_key?(callee.id)
      # Guard against recursive cycles by inserting nil first.
      @helper_alloc_cache[callee.id] = nil
      vt = collect_var_types(callee)
      label = find_returned_resource_alloc(callee, callee.body, vt)
      @helper_alloc_cache[callee.id] = label
      label
    end

    private def find_returned_resource_alloc(fn : CIR::Function, stmts : Array(CIR::Stmt), vt : Hash(String, String)) : String?
      return nil if stmts.empty?
      local_allocs = {} of String => String
      stmts.each_with_index do |s, idx|
        if s.kind == "assign" && (t = s.target) && (e = s.expr)
          if label = resource_alloc_label(fn, e, vt, allow_helper: false)
            local_allocs[t] = label
          end
        elsif s.kind == "return" && (e = s.expr)
          if label = resource_alloc_label(fn, e, vt, allow_helper: false)
            return label
          elsif e.kind == "var" && (vn = e.name) && (label = local_allocs[vn]?)
            return label
          end
        elsif idx == stmts.size - 1 && s.kind == "expr" && (e = s.expr)
          if label = resource_alloc_label(fn, e, vt, allow_helper: false)
            return label
          elsif e.kind == "var" && (vn = e.name) && (label = local_allocs[vn]?)
            return label
          end
        end
      end
      nil
    end

    # ------------------------------------------------------------------
    # Pattern 1: Unbounded resource-caching Hash(K, V).new { |h, k| ... }
    # ------------------------------------------------------------------

    private def check_hash_resource_caches(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      assigned_target : String?,
    ) : Nil
      stmts.each do |s|
        target = s.kind.in?("assign", "ivar_assign") ? s.target : assigned_target
        check_hash_expr(fn, s.cond.not_nil!, vt, nil) if s.cond
        check_hash_expr(fn, s.expr.not_nil!, vt, target) if s.expr
        check_hash_resource_caches(fn, s.body, vt, nil)
        check_hash_resource_caches(fn, s.else_body, vt, nil)
        check_hash_resource_caches(fn, s.ensure_body, vt, nil)
      end
    end

    private def check_hash_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      assigned_target : String?,
    ) : Nil
      if hash_default_block_expr?(expr) && (blk = expr.inlined_block)
        if found = find_unclosed_alloc_in_block(fn, blk, vt)
          alloc_label, alloc_span = found
          @hash_flagged_spans << {alloc_span.file, alloc_span.line, alloc_span.column}
          state_root = if t = assigned_target
                         "#{fn.owner}##{t}"
                       else
                         "#{fn.owner}##{fn.name}:hash_cache"
                       end
          emit(
            "high",
            "UNBOUNDED_RESOURCE_HASH_CACHE",
            state_root,
            fn,
            expr.span,
            "Hash default block lazily allocates closeable resource `#{alloc_label}` on lookup without eviction or bounded lifecycle.",
            "Use an explicit bounded cache that closes evicted handles, or scope resources with `File.open(...) { |f| ... }`.",
          )
        end
        return
      end

      check_hash_expr(fn, expr.target.not_nil!, vt, nil) if expr.target
      expr.args.each { |a| check_hash_expr(fn, a, vt, nil) }
      if blk = expr.inlined_block
        check_hash_resource_caches(fn, blk, vt, nil)
      end
    end

    private def hash_default_block_expr?(expr : CIR::Expr) : Bool
      return false unless expr.kind == "call" && expr.name == "new"
      blk = expr.inlined_block
      return false unless blk && !blk.empty?
      target_t = (expr.target.try(&.type_name) || "").lstrip(':')
      target_n = (expr.target.try(&.name) || "").lstrip(':')
      expr_t = expr.type_name.lstrip(':')
      target_t.starts_with?("Hash(") || target_n.starts_with?("Hash(") || expr_t.starts_with?("Hash(")
    end

    private def find_unclosed_alloc_in_block(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      ensure_closed : Set(String) = Set(String).new,
      root_stmts : Array(CIR::Stmt)? = nil,
    ) : Tuple(String, CIR::Span)?
      scope_root = root_stmts || stmts
      stmts.each do |s|
        if s.kind == "try_ensure"
          scoped_closed = ensure_closed.dup
          collect_closed_targets(s.ensure_body, scoped_closed)
          if found = find_unclosed_alloc_in_block(fn, s.body, vt, scoped_closed, scope_root)
            return found
          end
          if found = find_unclosed_alloc_in_block(fn, s.else_body, vt, ensure_closed, scope_root)
            return found
          end
          if found = find_unclosed_alloc_in_block(fn, s.ensure_body, vt, ensure_closed, scope_root)
            return found
          end
          next
        end

        if s.kind.in?("assign", "ivar_assign") && (e = s.expr)
          if label = resource_alloc_label(fn, e, vt)
            target = s.target
            safe = target && (ensure_closed.includes?(target) || closed_safely_in_fn?(scope_root, Set{target}))
            unless safe
              return {label, e.span}
            end
          elsif found = find_alloc_in_expr(fn, e, vt, ensure_closed, scope_root)
            return found
          end
        else
          if (c = s.cond) && (found = find_alloc_in_expr(fn, c, vt, ensure_closed, scope_root))
            return found
          end
          if (e = s.expr) && (found = find_alloc_in_expr(fn, e, vt, ensure_closed, scope_root))
            return found
          end
        end

        if found = find_unclosed_alloc_in_block(fn, s.body, vt, ensure_closed, scope_root)
          return found
        end
        if found = find_unclosed_alloc_in_block(fn, s.else_body, vt, ensure_closed, scope_root)
          return found
        end
        if found = find_unclosed_alloc_in_block(fn, s.ensure_body, vt, ensure_closed, scope_root)
          return found
        end
      end
      nil
    end

    private def find_alloc_in_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      ensure_closed : Set(String),
      root_stmts : Array(CIR::Stmt),
    ) : Tuple(String, CIR::Span)?
      if label = resource_alloc_label(fn, expr, vt)
        return {label, expr.span}
      end
      if (t = expr.target) && (found = find_alloc_in_expr(fn, t, vt, ensure_closed, root_stmts))
        return found
      end
      expr.args.each do |a|
        if found = find_alloc_in_expr(fn, a, vt, ensure_closed, root_stmts)
          return found
        end
      end
      if blk = expr.inlined_block
        if found = find_unclosed_alloc_in_block(fn, blk, vt, ensure_closed, root_stmts)
          return found
        end
      end
      nil
    end

    # ------------------------------------------------------------------
    # Pattern 2: Non-block allocation without ensure close / transfer
    #            and @ivar overwrite without closing previous handle
    # ------------------------------------------------------------------

    private def check_unclosed_allocations(fn : CIR::Function, vt : Hash(String, String)) : Nil
      # Sub-case 2a: Local variable assigned from non-block closeable resource.
      unless fn.name.in?("initialize", "load")
        implicit_returned = collect_implicit_return_vars(fn.body)
        local_allocs = [] of LocalAllocInfo
        collect_local_allocs(fn, fn.body, vt, Set(String).new, local_allocs)

        local_allocs.each do |alloc|
          next if @hash_flagged_spans.includes?({alloc.span.file, alloc.span.line, alloc.span.column})
          aliases = collect_aliases(fn.body, alloc.var_name)
          next if returned_or_transferred?(fn, fn.body, aliases, implicit_returned)
          next if closed_safely_in_fn?(fn.body, aliases)

          closed_somewhere = closed_anywhere?(fn.body, aliases)
          reason = if closed_somewhere
                     "is closed outside an `ensure` block and will leak if an exception is raised"
                   else
                     "is never closed in an `ensure` block or transferred to an owner"
                   end
          emit(
            "medium",
            "UNCLOSED_RESOURCE",
            "#{fn.owner}##{fn.name}:#{alloc.var_name}",
            fn,
            alloc.span,
            "Resource `#{alloc.var_name}` opened via `#{alloc.alloc_label}` #{reason}.",
            "Prefer block form (e.g. `File.open(...) { |f| ... }`) or close `#{alloc.var_name}` inside `ensure`.",
          )
        end
      end

      # Sub-case 2b: Overwriting an @ivar holding a closeable resource without closing it first.
      unless fn.owner.empty? || fn.owner == "<main>" || fn.name.in?("initialize", "load")
        check_ivar_overwrites(fn, fn.body, vt, closed_before: Set(String).new, saved_aliases: {} of String => Set(String), nil_guarded: Set(String).new)
      end
    end

    private def collect_local_allocs(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      ensure_closed : Set(String),
      results : Array(LocalAllocInfo),
    ) : Nil
      stmts.each do |s|
        if s.kind == "try_ensure"
          scoped = ensure_closed.dup
          collect_closed_targets(s.ensure_body, scoped)
          collect_local_allocs(fn, s.body, vt, scoped, results)
          collect_local_allocs(fn, s.else_body, vt, ensure_closed, results)
          collect_local_allocs(fn, s.ensure_body, vt, ensure_closed, results)
          next
        end

        if s.kind == "assign" && (var_name = s.target) && (e = s.expr)
          if !var_name.starts_with?('@') && !var_name.starts_with?('$') && !ensure_closed.includes?(var_name)
            if label = resource_alloc_label(fn, e, vt)
              results << LocalAllocInfo.new(var_name, label, e.span, fn.span)
            end
          end
        end

        if (c = s.cond) && (blk = c.inlined_block) && !hash_default_block_expr?(c)
          collect_local_allocs(fn, blk, vt, ensure_closed, results)
        end
        if (e = s.expr) && !hash_default_block_expr?(e)
          collect_local_allocs_in_expr(fn, e, vt, ensure_closed, results)
        end
        collect_local_allocs(fn, s.body, vt, ensure_closed, results)
        collect_local_allocs(fn, s.else_body, vt, ensure_closed, results)
        collect_local_allocs(fn, s.ensure_body, vt, ensure_closed, results)
      end
    end

    private def collect_local_allocs_in_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      ensure_closed : Set(String),
      results : Array(LocalAllocInfo),
    ) : Nil
      return if hash_default_block_expr?(expr)
      collect_local_allocs_in_expr(fn, expr.target.not_nil!, vt, ensure_closed, results) if expr.target
      expr.args.each { |a| collect_local_allocs_in_expr(fn, a, vt, ensure_closed, results) }
      if blk = expr.inlined_block
        collect_local_allocs(fn, blk, vt, ensure_closed, results)
      end
    end

    private def collect_aliases(stmts : Array(CIR::Stmt), root : String) : Set(String)
      aliases = Set{root}
      changed = true
      while changed
        changed = false
        scan_aliases(stmts, aliases) { changed = true }
      end
      aliases
    end

    private def scan_aliases(stmts : Array(CIR::Stmt), aliases : Set(String), &on_add : -> Nil) : Nil
      stmts.each do |s|
        if s.kind.in?("assign", "ivar_assign") && (t = s.target) && (e = s.expr)
          if e.kind == "var" && (en = e.name) && aliases.includes?(en)
            if aliases.add?(t)
              on_add.call
            end
          end
        end
        if (e = s.expr) && (blk = e.inlined_block)
          scan_aliases(blk, aliases, &on_add)
        end
        scan_aliases(s.body, aliases, &on_add)
        scan_aliases(s.else_body, aliases, &on_add)
        scan_aliases(s.ensure_body, aliases, &on_add)
      end
    end

    private def collect_implicit_return_vars(stmts : Array(CIR::Stmt)) : Set(String)
      vars = Set(String).new
      collect_tail_vars(stmts, vars)
      vars
    end

    private def collect_tail_vars(stmts : Array(CIR::Stmt), vars : Set(String)) : Nil
      last = stmts.last?
      return unless last
      case last.kind
      when "expr", "return"
        if e = last.expr
          collect_returned_value_vars(e, vars)
        end
      when "if"
        collect_tail_vars(last.body, vars)
        collect_tail_vars(last.else_body, vars)
      when "sync"
        collect_tail_vars(last.body, vars)
      when "try_ensure"
        collect_tail_vars(last.body, vars)
        collect_tail_vars(last.else_body, vars)
      when "assign"
        # An assignment as the final expression in Crystal evaluates to the RHS value.
        if t = last.target
          vars << t
        end
      end
    end

    private def returned_or_transferred?(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      aliases : Set(String),
      implicit_returned : Set(String),
    ) : Bool
      return true if implicit_returned.any? { |v| aliases.includes?(v) }
      stmts_return_or_transfer?(fn, stmts, aliases)
    end

    private def stmts_return_or_transfer?(fn : CIR::Function, stmts : Array(CIR::Stmt), aliases : Set(String)) : Bool
      stmts.any? do |s|
        case s.kind
        when "return"
          if (e = s.expr) && expr_yields_value_of?(e, aliases)
            return true
          end
        when "ivar_assign"
          if (e = s.expr) && expr_yields_value_of?(e, aliases)
            return true
          end
        when "assign"
          if (t = s.target) && (t.starts_with?("@@") || t.starts_with?('$')) && (e = s.expr) && expr_yields_value_of?(e, aliases)
            return true
          end
          if (e = s.expr) && expr_transfers_any?(fn, e, aliases)
            return true
          end
        when "spawn"
          if s.body.any? { |sub| stmt_references_any?(sub, aliases) }
            return true
          end
        else
          if (e = s.expr) && expr_transfers_any?(fn, e, aliases)
            return true
          end
        end

        stmts_return_or_transfer?(fn, s.body, aliases) ||
          stmts_return_or_transfer?(fn, s.else_body, aliases) ||
          stmts_return_or_transfer?(fn, s.ensure_body, aliases)
      end
    end

    private def expr_transfers_any?(fn : CIR::Function, expr : CIR::Expr, aliases : Set(String)) : Bool
      if expr.kind == "call"
        mname = expr.name || ""
        if mname == "spawn" && (blk = expr.inlined_block)
          return true if blk.any? { |s| stmt_references_any?(s, aliases) }
        end
        if expr.args.any? { |a| expr_yields_value_of?(a, aliases) }
          return true if TRANSFER_CALL_NAMES.includes?(mname)
          return true if mname.in?("new", "open")
          return true if mname.ends_with?('=')
          # Check if a project helper closes or stores the passed parameter.
          if helper_consumes_param?(fn, expr, aliases)
            return true
          end
        end
      end
      (expr.target && expr_transfers_any?(fn, expr.target.not_nil!, aliases)) ||
        expr.args.any? { |a| expr_transfers_any?(fn, a, aliases) } ||
        (expr.inlined_block && stmts_return_or_transfer?(fn, expr.inlined_block.not_nil!, aliases)) ||
        false
    end

    private def helper_consumes_param?(fn : CIR::Function, expr : CIR::Expr, aliases : Set(String)) : Bool
      vt = collect_var_types(fn)
      callees = resolve_simple_callees(fn, expr, vt)
      return false if callees.empty?
      expr.args.each_with_index do |arg, idx|
        next unless expr_yields_value_of?(arg, aliases)
        callees.each do |callee|
          next if callee.id == fn.id
          if param = callee.params[idx]?
            pset = Set{param.name}
            return true if closed_anywhere?(callee.body, pset)
            return true if stmts_return_or_transfer?(callee, callee.body, pset)
          end
        end
      end
      false
    end

    private def closed_safely_in_fn?(stmts : Array(CIR::Stmt), aliases : Set(String)) : Bool
      stmts.any? do |s|
        if s.kind == "try_ensure"
          ensure_closed = Set(String).new
          collect_closed_targets(s.ensure_body, ensure_closed)
          return true if aliases.any? { |a| ensure_closed.includes?(a) }

          body_closed = Set(String).new
          else_closed = Set(String).new
          collect_closed_targets(s.body, body_closed)
          collect_closed_targets(s.else_body, else_closed)
          if !s.else_body.empty? && aliases.any? { |a| body_closed.includes?(a) } && aliases.any? { |a| else_closed.includes?(a) }
            return true
          end
        end
        if (e = s.expr) && (blk = e.inlined_block)
          return true if closed_safely_in_fn?(blk, aliases)
        end
        closed_safely_in_fn?(s.body, aliases) ||
          closed_safely_in_fn?(s.else_body, aliases) ||
          closed_safely_in_fn?(s.ensure_body, aliases)
      end
    end

    private def closed_anywhere?(stmts : Array(CIR::Stmt), aliases : Set(String)) : Bool
      closed = Set(String).new
      collect_closed_targets(stmts, closed)
      aliases.any? { |a| closed.includes?(a) }
    end

    private def check_ivar_overwrites(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      closed_before : Set(String),
      saved_aliases : Hash(String, Set(String)),
      nil_guarded : Set(String),
    ) : Nil
      closed = closed_before.dup
      saved = saved_aliases.dup

      stmts.each do |s|
        case s.kind
        when "if"
          if cond = s.cond
            then_nil = nil_guarded.dup
            else_nil = nil_guarded.dup
            apply_nil_guard(cond, then_nil, positive: true)
            apply_nil_guard(cond, else_nil, positive: false)
            check_ivar_overwrites(fn, s.body, vt, closed, saved, then_nil)
            check_ivar_overwrites(fn, s.else_body, vt, closed, saved, else_nil)
            next
          end
        when "assign"
          if (local = s.target) && (e = s.expr) && e.kind == "ivar" && (iname = e.name)
            norm = "@#{iname.lstrip('@')}"
            (saved[local] ||= Set(String).new) << norm
          end
          collect_closed_in_stmt(s, closed, saved)
        when "ivar_assign"
          if (ivar_name = s.target) && (e = s.expr) && ivar_name.starts_with?('@') && !ivar_name.starts_with?("@@")
            norm = "@#{ivar_name.lstrip('@')}"
            prev_type = field_type_for(fn.owner, norm) || vt[norm]? || ""
            if closeable_type?(prev_type) && !closed.includes?(norm) && !nil_guarded.includes?(norm)
              if label = resource_alloc_label(fn, e, vt)
                # Skip if saved to a local alias that is closed later in the same method.
                saved_alias = saved.find { |_, ivs| ivs.includes?(norm) }.try(&.[0])
                unless saved_alias && closed_anywhere?(fn.body, Set{saved_alias})
                  emit(
                    "medium",
                    "RESOURCE_OVERWRITE_WITHOUT_CLOSE",
                    "#{fn.owner}##{norm}",
                    fn,
                    s.span,
                    "Overwriting closeable field `#{norm}` with `#{label}` without closing the previous handle first.",
                    "Call `#{norm}.try(&.close)` before reassigning `#{norm}`, or save the old handle and close it in `ensure`.",
                  )
                end
              end
            end
            closed.delete(norm)
          end
          next
        when "try_ensure"
          collect_closed_in_stmt(s, closed, saved)
          check_ivar_overwrites(fn, s.body, vt, closed, saved, nil_guarded)
          check_ivar_overwrites(fn, s.else_body, vt, closed, saved, nil_guarded)
          check_ivar_overwrites(fn, s.ensure_body, vt, closed, saved, nil_guarded)
          next
        else
          collect_closed_in_stmt(s, closed, saved)
        end

        if (e = s.expr) && (blk = e.inlined_block)
          check_ivar_overwrites(fn, blk, vt, closed, saved, nil_guarded)
        end
        check_ivar_overwrites(fn, s.body, vt, closed, saved, nil_guarded)
        check_ivar_overwrites(fn, s.else_body, vt, closed, saved, nil_guarded)
        check_ivar_overwrites(fn, s.ensure_body, vt, closed, saved, nil_guarded)
      end
    end

    private def apply_nil_guard(cond : CIR::Expr, nil_set : Set(String), positive : Bool) : Nil
      if cond.kind == "prim" && cond.op == CIR::PrimOp::BoolNot && (inner = cond.args.first?)
        apply_nil_guard(inner, nil_set, !positive)
        return
      end
      if cond.kind == "block" && (blk = cond.inlined_block) && !positive
        # Crystal 1.22.3 lowers `@ivar ||= expr` to `if (t = @ivar; t) then t else @ivar = expr end`.
        if blk.size == 2 &&
           blk[0].kind == "assign" &&
           (tmp = blk[0].target) &&
           (rhs = blk[0].expr) && rhs.kind == "ivar" && (name = rhs.name) &&
           blk[1].kind == "expr" && blk[1].expr.try(&.kind) == "var" && blk[1].expr.try(&.name) == tmp
          nil_set << "@#{name.lstrip('@')}"
          return
        end
      end
      if cond.kind == "ivar" && (name = cond.name) && !positive
        nil_set << "@#{name.lstrip('@')}"
      elsif cond.kind == "call" && cond.name == "nil?" && positive
        if (tgt = cond.target) && tgt.kind == "ivar" && (name = tgt.name)
          nil_set << "@#{name.lstrip('@')}"
        end
      elsif cond.kind == "prim" && cond.op == CIR::PrimOp::UnionTagCheck
        lhs = cond.target || cond.args[0]?
        rhs = cond.target ? cond.args[0]? : cond.args[1]?
        tag = rhs.try(&.value).try(&.as_s?) || ""
        if lhs && lhs.kind == "ivar" && (name = lhs.name) && (tag == "Nil" || tag == "::Nil") && positive
          nil_set << "@#{name.lstrip('@')}"
        end
      end
    end

    private def collect_closed_in_stmt(stmt : CIR::Stmt, closed : Set(String), saved : Hash(String, Set(String))) : Nil
      raw = Set(String).new
      collect_closed_in_expr(stmt.cond.not_nil!, raw) if stmt.cond
      collect_closed_in_expr(stmt.expr.not_nil!, raw) if stmt.expr
      raw.each do |name|
        closed << name
        if ivs = saved[name]?
          ivs.each { |iv| closed << iv }
        end
      end
    end

    private def field_type_for(owner : String, ivar_name : String) : String?
      norm = ivar_name.lstrip('@')
      if td = @types_by_name[owner]?
        if f = td.fields.find { |fld| fld.name.lstrip('@') == norm }
          return f.type_name unless f.type_name.empty? || f.type_name == "Unknown"
        end
      end
      nil
    end

    # ------------------------------------------------------------------
    # Pattern 3: Partial-init resource leak in initialize / load
    # ------------------------------------------------------------------

    private def check_partial_init_leaks(fn : CIR::Function, vt : Hash(String, String)) : Nil
      protected_closes = Set(String).new
      check_partial_init_stmts(fn, fn.body, vt, protected_closes, [] of OpenedResource)
    end

    private def check_partial_init_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      protected_closes : Set(String),
      opened : Array(OpenedResource),
    ) : Nil
      stmts.each_with_index do |s, idx|
        if s.kind == "try_ensure"
          scoped_protected = protected_closes.dup
          collect_closed_targets(s.else_body, scoped_protected)
          collect_closed_targets(s.ensure_body, scoped_protected)
          if stmts_call_self_close?(s.else_body) || stmts_call_self_close?(s.ensure_body)
            opened.each { |r| r.aliases.each { |a| scoped_protected << a } }
            # Mark a sentinel so subsequent opens in this try_ensure body are also covered.
            scoped_protected << "__self_close__"
          end
          check_partial_init_stmts(fn, s.body, vt, scoped_protected, opened.dup)
          check_partial_init_stmts(fn, s.else_body, vt, protected_closes, [] of OpenedResource)
          check_partial_init_stmts(fn, s.ensure_body, vt, protected_closes, [] of OpenedResource)
          next
        end

        # Track aliases of already-opened resources.
        if s.kind.in?("assign", "ivar_assign") && (t = s.target) && (e = s.expr) && e.kind.in?("var", "ivar") && (en = e.name)
          opened.each do |res|
            if res.target == en || res.aliases.includes?(en)
              res.aliases << t
            end
          end
        end

        # Check if this statement itself allocates a resource.
        if s.kind.in?("assign", "ivar_assign") && (target = s.target) && (e = s.expr)
          # First check if allocating a second resource could fail and leak earlier ones.
          if label = resource_alloc_label(fn, e, vt, allow_helper: true)
            unless opened.empty?
              report_unprotected_partial_init(fn, opened, protected_closes, label)
            end
            aliases = Set{target}
            opened << OpenedResource.new(target, label, s.span, aliases)
            next
          end
        end

        # Check for a subsequent fallible call after at least one open resource.
        if !opened.empty?
          if fallible = find_fallible_label_in_stmt(fn, s, vt)
            report_unprotected_partial_init(fn, opened, protected_closes, fallible)
          end
        end

        # Descend into nested blocks (sync, if, etc.) without leaking sibling branch state.
        if s.kind == "if"
          check_partial_init_stmts(fn, s.body, vt, protected_closes, opened.dup)
          check_partial_init_stmts(fn, s.else_body, vt, protected_closes, opened.dup)
        elsif s.kind == "sync"
          check_partial_init_stmts(fn, s.body, vt, protected_closes, opened)
        else
          if (e = s.expr) && (blk = e.inlined_block)
            check_partial_init_stmts(fn, blk, vt, protected_closes, opened)
          end
        end
      end
    end

    private def report_unprotected_partial_init(
      fn : CIR::Function,
      opened : Array(OpenedResource),
      protected_closes : Set(String),
      fallible_label : String,
    ) : Nil
      opened.each do |res|
        next if res.aliases.any? { |a| protected_closes.includes?(a) }
        next if protected_closes.includes?("__self_close__") && res.aliases.any?(&.starts_with?('@'))
        next if @partial_init_flagged.includes?({fn.id, res.target})
        @partial_init_flagged << {fn.id, res.target}
        emit(
          "medium",
          "PARTIAL_INIT_RESOURCE_LEAK",
          "#{fn.owner}##{res.target}",
          fn,
          res.span,
          "Resource `#{res.target}` (opened via `#{res.alloc_label}`) may leak if subsequent call `#{fallible_label}` raises before `#{fn.name}` completes.",
          "Close `#{res.target}` in a `rescue` block (`#{res.target}.try(&.close); raise ex`) or guard with `ensure #{res.target}.try(&.close) unless initialized`.",
        )
      end
    end

    private def find_fallible_label_in_stmt(fn : CIR::Function, stmt : CIR::Stmt, vt : Hash(String, String)) : String?
      return "raise" if stmt.kind == "raise"
      if (c = stmt.cond) && (label = find_fallible_label_in_expr(fn, c, vt))
        return label
      end
      if (e = stmt.expr) && (label = find_fallible_label_in_expr(fn, e, vt))
        return label
      end
      nil
    end

    private def find_fallible_label_in_expr(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : String?
      if expr.kind == "call"
        mname = expr.name || ""
        return "raise" if mname == "raise"
        return nil if log_receiver?(expr)

        recv = expr.target
        recv_name = (recv.try(&.name) || "").lstrip(':')
        recv_type = (recv.try(&.type_name) || "").lstrip(':').rchop(".class")
        recv_base = base_type(recv_type)

        if (recv_name == "File" || recv_base == "File") && FALLIBLE_FILE_METHODS.includes?(mname)
          return "File.#{mname}"
        end

        if label = resource_alloc_label(fn, expr, vt, allow_helper: true)
          return label
        end

        if FALLIBLE_IO_METHODS.includes?(mname)
          return nil if recv_type.includes?("IO::Memory")
          if recv_base.in?("File", "IO", "IO::FileDescriptor", "IO::Buffered", "JSON", "YAML") ||
             SOCKET_TYPES.includes?(recv_base) ||
             recv_base == "Socket" ||
             recv_type.includes?("Socket") ||
             recv_type.includes?("HTTP::Client") ||
             closeable_type?(recv_type)
            label_owner = recv_base.empty? ? recv_name : recv_base
            return label_owner.empty? ? mname : "#{label_owner}##{mname}"
          end
        end

        if mname == "map" && (recv_name == "File" || recv_base == "File" || recv_name.includes?("Mmap"))
          return "#{recv_name.empty? ? recv_base : recv_name}.map"
        end

        # Skip pure local/stdlib constructors that don't allocate OS resources.
        callees = resolve_simple_callees(fn, expr, vt)
        callees.each do |callee|
          next if callee.id == fn.id
          if callee.effects.includes?(CIR::Effect::MayRaise)
            return callee.owner.empty? ? callee.name : "#{callee.owner}##{callee.name}"
          end
        end
      end

      if (t = expr.target) && (label = find_fallible_label_in_expr(fn, t, vt))
        return label
      end
      expr.args.each do |a|
        if label = find_fallible_label_in_expr(fn, a, vt)
          return label
        end
      end
      if blk = expr.inlined_block
        blk.each do |s|
          if label = find_fallible_label_in_stmt(fn, s, vt)
            return label
          end
        end
      end
      nil
    end

    # ------------------------------------------------------------------
    # Pattern 4: Unchecked spawn retry/wait loop in closeable class
    # ------------------------------------------------------------------

    private def check_unchecked_spawn_loops(fn : CIR::Function, vt : Hash(String, String)) : Nil
      owner = fn.owner
      return if owner.empty? || owner == "<main>"
      return unless @closeable_types.includes?(owner) || @stoppable_types.includes?(owner)

      ivars = @lifecycle_ivars_by_owner[owner]? || Set(String).new
      preds = @lifecycle_preds_by_owner[owner]? || Set(String).new
      return if ivars.empty? && preds.empty?

      scan_for_spawns(fn, fn.body, vt, owner, ivars, preds)
    end

    private def scan_for_spawns(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      owner : String,
      ivars : Set(String),
      preds : Set(String),
    ) : Nil
      stmts.each do |s|
        if s.kind == "spawn"
          inspect_spawn_body(fn, s.body, vt, owner, ivars, preds, depth: 0, visited: Set{fn.id})
          next
        end
        if c = s.cond
          scan_expr_for_spawns(fn, c, vt, owner, ivars, preds)
        end
        if e = s.expr
          scan_expr_for_spawns(fn, e, vt, owner, ivars, preds)
        end
        scan_for_spawns(fn, s.body, vt, owner, ivars, preds)
        scan_for_spawns(fn, s.else_body, vt, owner, ivars, preds)
        scan_for_spawns(fn, s.ensure_body, vt, owner, ivars, preds)
      end
    end

    private def scan_expr_for_spawns(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      owner : String,
      ivars : Set(String),
      preds : Set(String),
    ) : Nil
      if expr.kind == "call" && expr.name == "spawn" && (blk = expr.inlined_block)
        inspect_spawn_body(fn, blk, vt, owner, ivars, preds, depth: 0, visited: Set{fn.id})
        return
      end
      scan_expr_for_spawns(fn, expr.target.not_nil!, vt, owner, ivars, preds) if expr.target
      expr.args.each { |a| scan_expr_for_spawns(fn, a, vt, owner, ivars, preds) }
      if blk = expr.inlined_block
        scan_for_spawns(fn, blk, vt, owner, ivars, preds)
      end
    end

    private def inspect_spawn_body(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      owner : String,
      ivars : Set(String),
      preds : Set(String),
      depth : Int32,
      visited : Set(String),
    ) : Nil
      stmts.each do |s|
        if s.kind == "while"
          check_spawn_while_stmt(fn, s, vt, owner, ivars, preds)
          next
        end
        if e = s.expr
          inspect_spawn_expr(fn, e, vt, owner, ivars, preds, depth, visited)
        end
        if c = s.cond
          inspect_spawn_expr(fn, c, vt, owner, ivars, preds, depth, visited)
        end
        inspect_spawn_body(fn, s.body, vt, owner, ivars, preds, depth, visited)
        inspect_spawn_body(fn, s.else_body, vt, owner, ivars, preds, depth, visited)
        inspect_spawn_body(fn, s.ensure_body, vt, owner, ivars, preds, depth, visited)
      end
    end

    private def inspect_spawn_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      owner : String,
      ivars : Set(String),
      preds : Set(String),
      depth : Int32,
      visited : Set(String),
    ) : Nil
      if expr.kind == "call" && expr.name == "loop" && (blk = expr.inlined_block)
        blk.each do |sub|
          if sub.kind == "while"
            check_spawn_while_stmt(fn, sub, vt, owner, ivars, preds)
          end
        end
        return
      end

      if expr.kind == "call" && depth < MAX_SPAWN_HELPER_DEPTH && (mname = expr.name) && mname != "spawn"
        is_self_call = expr.target.nil? || expr.target.try(&.name) == "self"
        if is_self_call
          resolve_simple_callees(fn, expr, vt).each do |callee|
            next unless callee.owner == owner
            next unless visited.add?(callee.id)
            cvt = collect_var_types(callee)
            inspect_spawn_body(callee, callee.body, cvt, owner, ivars, preds, depth + 1, visited)
          end
        end
      end

      inspect_spawn_expr(fn, expr.target.not_nil!, vt, owner, ivars, preds, depth, visited) if expr.target
      expr.args.each { |a| inspect_spawn_expr(fn, a, vt, owner, ivars, preds, depth, visited) }
      if blk = expr.inlined_block
        inspect_spawn_body(fn, blk, vt, owner, ivars, preds, depth, visited)
      end
    end

    private def check_spawn_while_stmt(
      fn : CIR::Function,
      while_stmt : CIR::Stmt,
      vt : Hash(String, String),
      owner : String,
      ivars : Set(String),
      preds : Set(String),
    ) : Nil
      return if bounded_counter_loop?(while_stmt.cond, while_stmt.body)
      return if loop_checks_lifecycle_or_signal?(fn, while_stmt, vt, owner, ivars, preds)

      if work_label = find_spawn_work_call(fn, while_stmt.body, vt, owner, depth: 0, visited: Set{fn.id})
        flags_desc = (ivars.to_a + preds.to_a).sort.first(3).join(", ")
        emit(
          "medium",
          "UNCHECKED_SPAWN_LOOP",
          "#{owner}##{fn.name}:spawn_loop",
          fn,
          while_stmt.span,
          "Spawned loop performs `#{work_label}` without checking lifecycle flag/predicate (#{flags_desc}) or a `receive`/`select` close signal.",
          "Guard the loop condition or `break` using #{flags_desc} (or `select` on a shutdown channel) so the fiber exits cleanly when closed.",
        )
      end
    end

    private def bounded_counter_loop?(cond : CIR::Expr?, body : Array(CIR::Stmt)) : Bool
      return false unless cond
      return false if cond.kind == "lit_bool" && cond.value.try(&.as_bool?) == true
      if cond.kind == "prim" && cond.op.try(&.in?(CIR::PrimOp::Lt, CIR::PrimOp::Lte, CIR::PrimOp::Gt, CIR::PrimOp::Gte))
        lhs = cond.target || cond.args[0]?
        if lhs && lhs.kind == "var" && (vname = lhs.name) && !vname.starts_with?('@')
          return true if stmts_assign_var?(body, vname)
        end
      end
      false
    end

    private def stmts_assign_var?(stmts : Array(CIR::Stmt), var_name : String) : Bool
      stmts.any? do |s|
        (s.kind == "assign" && s.target == var_name) ||
          stmts_assign_var?(s.body, var_name) ||
          stmts_assign_var?(s.else_body, var_name) ||
          stmts_assign_var?(s.ensure_body, var_name)
      end
    end

    private def loop_checks_lifecycle_or_signal?(
      fn : CIR::Function,
      while_stmt : CIR::Stmt,
      vt : Hash(String, String),
      owner : String,
      ivars : Set(String),
      preds : Set(String),
    ) : Bool
      visited = Set{fn.id}
      if (c = while_stmt.cond) && expr_checks_lifecycle_or_signal?(fn, c, vt, owner, ivars, preds, depth: 0, visited: visited)
        return true
      end
      stmts_check_lifecycle_or_signal?(fn, while_stmt.body, vt, owner, ivars, preds, depth: 0, visited: visited)
    end

    private def stmts_check_lifecycle_or_signal?(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      owner : String,
      ivars : Set(String),
      preds : Set(String),
      depth : Int32,
      visited : Set(String),
    ) : Bool
      stmts.any? do |s|
        (s.cond && expr_checks_lifecycle_or_signal?(fn, s.cond.not_nil!, vt, owner, ivars, preds, depth, visited)) ||
          (s.expr && expr_checks_lifecycle_or_signal?(fn, s.expr.not_nil!, vt, owner, ivars, preds, depth, visited)) ||
          stmts_check_lifecycle_or_signal?(fn, s.body, vt, owner, ivars, preds, depth, visited) ||
          stmts_check_lifecycle_or_signal?(fn, s.else_body, vt, owner, ivars, preds, depth, visited) ||
          stmts_check_lifecycle_or_signal?(fn, s.ensure_body, vt, owner, ivars, preds, depth, visited)
      end
    end

    private def expr_checks_lifecycle_or_signal?(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      owner : String,
      ivars : Set(String),
      preds : Set(String),
      depth : Int32,
      visited : Set(String),
    ) : Bool
      if expr.kind == "ivar" && (name = expr.name)
        return true if ivars.includes?("@#{name.lstrip('@')}")
      elsif expr.kind == "unsupported" && expr.name == "Crystal::Select"
        return true
      elsif expr.kind == "call" && (mname = expr.name)
        return true if STOP_SIGNAL_CALL_NAMES.includes?(mname)
        is_self = expr.target.nil? || expr.target.try(&.name) == "self"
        if is_self && preds.includes?(mname)
          return true
        end
        if is_self && depth < 1
          resolve_simple_callees(fn, expr, vt).each do |callee|
            next unless callee.owner == owner
            next unless visited.add?(callee.id)
            cvt = collect_var_types(callee)
            return true if stmts_check_lifecycle_or_signal?(callee, callee.body, cvt, owner, ivars, preds, depth + 1, visited)
          end
        end
      end

      (expr.target && expr_checks_lifecycle_or_signal?(fn, expr.target.not_nil!, vt, owner, ivars, preds, depth, visited)) ||
        expr.args.any? { |a| expr_checks_lifecycle_or_signal?(fn, a, vt, owner, ivars, preds, depth, visited) } ||
        (expr.inlined_block && stmts_check_lifecycle_or_signal?(fn, expr.inlined_block.not_nil!, vt, owner, ivars, preds, depth, visited)) ||
        false
    end

    private def find_spawn_work_call(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      vt : Hash(String, String),
      owner : String,
      depth : Int32,
      visited : Set(String),
    ) : String?
      stmts.each do |s|
        if (c = s.cond) && (label = find_spawn_work_in_expr(fn, c, vt, owner, depth, visited))
          return label
        end
        if (e = s.expr) && (label = find_spawn_work_in_expr(fn, e, vt, owner, depth, visited))
          return label
        end
        if label = find_spawn_work_call(fn, s.body, vt, owner, depth, visited)
          return label
        end
        if label = find_spawn_work_call(fn, s.else_body, vt, owner, depth, visited)
          return label
        end
        if label = find_spawn_work_call(fn, s.ensure_body, vt, owner, depth, visited)
          return label
        end
      end
      nil
    end

    private def find_spawn_work_in_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      vt : Hash(String, String),
      owner : String,
      depth : Int32,
      visited : Set(String),
    ) : String?
      if expr.kind == "call" && (mname = expr.name) && !log_receiver?(expr)
        recv_type = expr.target.try(&.type_name) || ""
        unless recv_type.includes?("IO::Memory")
          if SPAWN_WORK_CALL_NAMES.includes?(mname) || mname.includes?("retry") || mname.includes?("reconnect") || mname.includes?("backoff")
            return mname
          end
        end
        if depth < 1
          is_self = expr.target.nil? || expr.target.try(&.name) == "self"
          if is_self
            resolve_simple_callees(fn, expr, vt).each do |callee|
              next unless callee.owner == owner
              next unless visited.add?(callee.id)
              cvt = collect_var_types(callee)
              if label = find_spawn_work_call(callee, callee.body, cvt, owner, depth + 1, visited)
                return label
              end
            end
          end
        end
      end
      if (t = expr.target) && (label = find_spawn_work_in_expr(fn, t, vt, owner, depth, visited))
        return label
      end
      expr.args.each do |a|
        if label = find_spawn_work_in_expr(fn, a, vt, owner, depth, visited)
          return label
        end
      end
      if blk = expr.inlined_block
        if label = find_spawn_work_call(fn, blk, vt, owner, depth, visited)
          return label
        end
      end
      nil
    end

    # ------------------------------------------------------------------
    # Shared AST/CIR helpers
    # ------------------------------------------------------------------

    private def collect_closed_targets(stmts : Array(CIR::Stmt), closed : Set(String)) : Nil
      stmts.each do |s|
        collect_closed_in_expr(s.cond.not_nil!, closed) if s.cond
        collect_closed_in_expr(s.expr.not_nil!, closed) if s.expr
        collect_closed_targets(s.body, closed)
        collect_closed_targets(s.else_body, closed)
        collect_closed_targets(s.ensure_body, closed)
      end
    end

    private def collect_closed_in_expr(expr : CIR::Expr, closed : Set(String)) : Nil
      if expr.kind == "call"
        mname = expr.name || ""
        if mname == "close" && (tgt = expr.target) && tgt.kind.in?("var", "ivar") && (name = tgt.name)
          closed << (tgt.kind == "ivar" ? "@#{name.lstrip('@')}" : name)
        elsif mname == "try" && (tgt = expr.target) && tgt.kind.in?("var", "ivar") && (name = tgt.name)
          if (blk = expr.inlined_block) && stmts_call_close?(blk)
            closed << (tgt.kind == "ivar" ? "@#{name.lstrip('@')}" : name)
          end
        end
      end
      collect_closed_in_expr(expr.target.not_nil!, closed) if expr.target
      expr.args.each { |a| collect_closed_in_expr(a, closed) }
      if blk = expr.inlined_block
        collect_closed_targets(blk, closed)
      end
    end

    private def stmts_call_close?(stmts : Array(CIR::Stmt)) : Bool
      stmts.any? do |s|
        (s.expr && expr_calls_close?(s.expr.not_nil!)) ||
          stmts_call_close?(s.body) ||
          stmts_call_close?(s.else_body)
      end
    end

    private def expr_calls_close?(expr : CIR::Expr) : Bool
      return true if expr.kind == "call" && expr.name == "close"
      (expr.target && expr_calls_close?(expr.target.not_nil!)) ||
        expr.args.any? { |a| expr_calls_close?(a) } ||
        (expr.inlined_block && stmts_call_close?(expr.inlined_block.not_nil!)) ||
        false
    end

    private def stmt_references_any?(stmt : CIR::Stmt, names : Set(String)) : Bool
      (stmt.cond && expr_references_any?(stmt.cond.not_nil!, names)) ||
        (stmt.expr && expr_references_any?(stmt.expr.not_nil!, names)) ||
        stmt.body.any? { |s| stmt_references_any?(s, names) } ||
        stmt.else_body.any? { |s| stmt_references_any?(s, names) } ||
        stmt.ensure_body.any? { |s| stmt_references_any?(s, names) }
    end

    private def expr_references_any?(expr : CIR::Expr, names : Set(String)) : Bool
      if expr.kind.in?("var", "ivar") && (n = expr.name) && names.includes?(n)
        return true
      end
      (expr.target && expr_references_any?(expr.target.not_nil!, names)) ||
        expr.args.any? { |a| expr_references_any?(a, names) } ||
        (expr.inlined_block && expr.inlined_block.not_nil!.any? { |s| stmt_references_any?(s, names) }) ||
        false
    end

    private def stmts_call_self_close?(stmts : Array(CIR::Stmt)) : Bool
      stmts.any? do |s|
        (s.expr && expr_calls_self_close?(s.expr.not_nil!)) ||
          stmts_call_self_close?(s.body) ||
          stmts_call_self_close?(s.else_body) ||
          stmts_call_self_close?(s.ensure_body)
      end
    end

    private def expr_calls_self_close?(expr : CIR::Expr) : Bool
      if expr.kind == "call" && expr.name == "close" && expr.args.empty?
        tgt = expr.target
        return true if tgt.nil? || tgt.name == "self"
      end
      (expr.target && expr_calls_self_close?(expr.target.not_nil!)) ||
        expr.args.any? { |a| expr_calls_self_close?(a) } ||
        (expr.inlined_block && stmts_call_self_close?(expr.inlined_block.not_nil!)) ||
        false
    end

    private def expr_yields_value_of?(expr : CIR::Expr, names : Set(String)) : Bool
      case expr.kind
      when "var", "ivar"
        if n = expr.name
          return names.includes?(n)
        end
        false
      when "if"
        (expr.args[0]?.try { |e| expr_yields_value_of?(e, names) } || false) ||
          (expr.args[1]?.try { |e| expr_yields_value_of?(e, names) } || false)
      when "prim"
        if expr.op.try(&.in?(CIR::PrimOp::NotNilChecked, CIR::PrimOp::UnionDowncastChecked, CIR::PrimOp::UnionDowncastNilable))
          operand = expr.target || expr.args.first?
          return operand ? expr_yields_value_of?(operand, names) : false
        end
        false
      when "call"
        mname = expr.name || ""
        if mname.in?("new", "open", "tuple", "named_tuple")
          return expr.args.any? { |a| expr_yields_value_of?(a, names) }
        elsif mname.in?("synchronize", "read", "write", "lock", "replace", "shared") && (blk = expr.inlined_block)
          tail = Set(String).new
          blk.each do |s|
            if s.kind == "sync"
              collect_tail_vars(s.body, tail)
            end
          end
          return tail.any? { |v| names.includes?(v) }
        end
        false
      when "tuple", "array", "named_tuple"
        expr.args.any? { |a| expr_yields_value_of?(a, names) }
      else
        false
      end
    end

    private def collect_returned_value_vars(expr : CIR::Expr, vars : Set(String)) : Nil
      case expr.kind
      when "var"
        if n = expr.name
          vars << n
        end
      when "if"
        collect_returned_value_vars(expr.args[0], vars) if expr.args[0]?
        collect_returned_value_vars(expr.args[1], vars) if expr.args[1]?
      when "prim"
        if expr.op.try(&.in?(CIR::PrimOp::NotNilChecked, CIR::PrimOp::UnionDowncastChecked, CIR::PrimOp::UnionDowncastNilable))
          if operand = expr.target || expr.args.first?
            collect_returned_value_vars(operand, vars)
          end
        end
      when "call"
        mname = expr.name || ""
        if mname.in?("new", "open", "tuple", "named_tuple")
          expr.args.each { |a| collect_returned_value_vars(a, vars) }
        elsif blk = expr.inlined_block
          blk.each do |s|
            collect_tail_vars(s.body, vars) if s.kind.in?("sync", "if", "try_ensure")
          end
        end
      when "tuple", "array", "named_tuple"
        expr.args.each { |a| collect_returned_value_vars(a, vars) }
      end
    end

    private def log_receiver?(expr : CIR::Expr) : Bool
      rn = (expr.target.try(&.name) || "").lstrip(':')
      rt = expr.target.try(&.type_name) || ""
      LOG_RECEIVERS.includes?(rn) || rt.starts_with?("Log")
    end

    private def resolve_simple_callees(fn : CIR::Function, expr : CIR::Expr, vt : Hash(String, String)) : Array(CIR::Function)
      mname = expr.name
      return [] of CIR::Function unless mname
      owners = [] of String
      if tgt = expr.target
        if tgt.name == "self"
          owners << fn.owner
        elsif tgt.kind == "const" && (cn = tgt.name)
          owners << cn.lstrip(':')
        else
          rt = if !tgt.type_name.empty? && tgt.type_name != "Unknown"
                 tgt.type_name
               elsif tgt.kind.in?("var", "ivar", "cvar") && (n = tgt.name)
                 vt[n]? || ""
               else
                 ""
               end
          non_nil_type_members(rt).each do |part|
            owners << part.rchop(".class")
          end
        end
      else
        owners << fn.owner
      end

      found = [] of CIR::Function
      seen = Set(String).new
      owners.uniq.each do |owner|
        candidates = @funcs_by_owner_name[{owner, mname}]?
        unless candidates
          if parents = @types_by_name[owner]?.try(&.parents)
            parents.each do |par|
              if pcands = @funcs_by_owner_name[{par, mname}]?
                candidates = pcands
                break
              end
            end
          end
        end
        next unless candidates
        narrowed = if candidates.size > 1
                     by_arity = candidates.select { |c| c.params.size == expr.args.size }
                     by_arity.empty? ? candidates : by_arity
                   else
                     candidates
                   end
        narrowed.each do |c|
          next if seen.includes?(c.id)
          seen << c.id
          found << c
        end
      end
      found
    end

    private def collect_var_types(fn : CIR::Function) : Hash(String, String)
      vt = {} of String => String
      if td = @types_by_name[fn.owner]?
        td.fields.each do |f|
          next if f.type_name.empty? || f.type_name == "Unknown"
          vt["@#{f.name.lstrip('@')}"] = f.type_name
        end
        td.class_fields.try &.each do |f|
          next if f.type_name.empty? || f.type_name == "Unknown"
          vt[f.name] = f.type_name
        end
      end
      fn.params.each { |p| vt[p.name] = p.type_name unless p.type_name.empty? || p.type_name == "Unknown" }
      scan_vt(fn.body, vt)
      vt
    end

    private def scan_vt(stmts : Array(CIR::Stmt), vt : Hash(String, String)) : Nil
      stmts.each do |s|
        if (t = s.target) && (e = s.expr) && !e.type_name.empty? && e.type_name != "Unknown"
          vt[t] ||= e.type_name
        end
        scan_vt_expr(s.cond.not_nil!, vt) if s.cond
        scan_vt_expr(s.expr.not_nil!, vt) if s.expr
        scan_vt(s.body, vt)
        scan_vt(s.else_body, vt)
        scan_vt(s.ensure_body, vt)
      end
    end

    private def scan_vt_expr(e : CIR::Expr, vt : Hash(String, String)) : Nil
      scan_vt_expr(e.target.not_nil!, vt) if e.target
      e.args.each { |a| scan_vt_expr(a, vt) }
      scan_vt(e.inlined_block.not_nil!, vt) if e.inlined_block
    end
  end
end
