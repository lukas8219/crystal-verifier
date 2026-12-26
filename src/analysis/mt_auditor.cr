require "../cir"
require "./escape_analyzer"
require "./immutability_analyzer"
require "./lock_propagation"
require "./confinement_analyzer"
require "./mhp_analyzer"

module CrystalVerifier::Analysis
  # Multi-threaded (-Dpreview_mt) concurrency auditor operating on CIR::Module.
  #
  # Emits structured CIR::Diagnostic findings with exact `file:line:column`:
  # - `MT000_CHANNEL_ALIAS_AFTER_SEND`: unsynchronized aliasing of mutable
  #   non-`@[Immutable]` values sent over `Channel#send` or captured in `spawn`.
  # - `MT001_MULTIWORD_TEARING`: unsynchronized shared mutable `@ivar` with
  #   x86_64 ABI byte size > 8 (or known multi-word types).
  # - `MT002_COLLECTION_RACE`: unsynchronized shared `Hash`, `Deque`, or `Set`
  #   reads, iterations, or writes.
  # - `MT003_HIDDEN_CACHE_RACE`: hidden non-atomic stdlib caches (e.g.
  #   `String#size` mutating `@length` on a shared `String`).
  # - `MT004_FFI_DUPLEX_UB`: duplex sharing of `OpenSSL::SSL::Socket` across
  #   read/write paths without a lock.
  class MTAuditor
    CODE_ALIAS_AFTER_SEND = "MT000_CHANNEL_ALIAS_AFTER_SEND"
    CODE_MULTIWORD_TEAR   = "MT001_MULTIWORD_TEARING"
    CODE_COLLECTION_RACE  = "MT002_COLLECTION_RACE"
    CODE_HIDDEN_CACHE     = "MT003_HIDDEN_CACHE_RACE"
    CODE_FFI_DUPLEX_UB    = "MT004_FFI_DUPLEX_UB"

    KNOWN_MULTIWORD_TYPES = Set{
      "Time::Span", "Time::Instant", "Time",
      "Bytes", "Slice", "GC::ProfStats",
      "UUID", "Int128", "UInt128",
      "Tuple", "NamedTuple", "Union",
    }

    KNOWN_REF_BASES = Set{
      "String", "Array", "Hash", "Deque", "Set", "Channel",
      "Pointer", "Proc", "Object", "Reference", "Class",
      "IO", "IO::Memory", "IO::FileDescriptor", "IO::Buffered",
      "TCPSocket", "UDPSocket", "UNIXSocket", "Socket",
      "OpenSSL::SSL::Socket", "OpenSSL::SSL::Socket::Client", "OpenSSL::SSL::Socket::Server",
      "Mutex", "RWLock", "Fiber", "Regex", "Exception",
    }

    UNSAFE_COLLECTIONS         = Set{"Hash", "Deque", "Set", "Radix::Tree"}
    GLOBAL_MUTABLE_COLLECTIONS = Set{"Hash", "Deque", "Set", "Array", "Radix::Tree"}

    STRING_CACHE_METHODS = Set{
      "size", "each_char", "chars", "char_at", "codepoint_at",
    }

    SSL_READ_METHODS = Set{
      "read", "read_byte", "read_bytes", "read_fully", "gets",
      "receive", "peek", "read_utf8", "read_char",
    }

    SSL_WRITE_METHODS = Set{
      "write", "write_byte", "write_bytes", "print", "puts",
      "printf", "flush", "send", "close",
    }

    private record AccessSite,
      owner : String,
      ivar_name : String?,
      var_name : String?,
      type_name : String,
      method_name : String,
      function_id : String,
      synchronized : Bool,
      in_spawn : Bool,
      span : CIR::Span

    getter escape_result : EscapeResult?

    def initialize(
      @mod : CIR::Module,
      extra_shared_roots : Enumerable(String) = [] of String,
      @use_default_shared_roots : Bool = true,
      confined : Hash(String, Array(String)) = {} of String => Array(String),
    )
      @extra_shared_roots = extra_shared_roots.to_a
      @confined = confined
      @types_by_name = {} of String => CIR::TypeDef
      @mod.types.each { |td| @types_by_name[td.name] = td }
      @diagnostics = [] of CIR::Diagnostic
      @seen_diags = Set(Tuple(String, String, Int32, Int32, String)).new
      @escape_result = nil
      @global_getter_targets = {} of String => Tuple(String, String)
      @mutated_globals = Set(String).new
    end

    def audit : Array(CIR::Diagnostic)
      @diagnostics = [] of CIR::Diagnostic
      @seen_diags = Set(Tuple(String, String, Int32, Int32, String)).new

      analyzer = EscapeAnalyzer.new(
        @mod,
        extra_shared_roots: @extra_shared_roots,
        use_default_shared_roots: @use_default_shared_roots,
      )
      escape = analyzer.analyze
      @escape_result = escape
      imm = ImmutabilityAnalyzer.new(@mod).analyze
      lp = LockPropagation.new(@mod)
      inherited = lp.compute
      yield_locks = lp.compute_yield_locks
      conf = ConfinementAnalyzer.new(@mod, @confined)
      effective_shared_roots = Set(String).new
      if @use_default_shared_roots
        EscapeAnalyzer::DEFAULT_SHARED_ROOTS.each { |r| effective_shared_roots << r }
      end
      @extra_shared_roots.each { |r| effective_shared_roots << r }
      mhp = MhpAnalyzer.new(@mod, escape, effective_shared_roots).analyze

      conf.audit.each do |diag|
        add_diagnostic(
          code: diag.code,
          severity: diag.severity,
          message: diag.message,
          span: diag.span,
        )
      end

      emit_channel_alias_diagnostics(escape)
      audit_multiword_tearing(escape, imm, inherited, yield_locks, conf, mhp)
      audit_function_races(escape, imm, inherited, yield_locks, conf, mhp)

      @diagnostics.sort_by { |d| {d.span.file, d.span.line, d.span.column, d.code, d.message} }
    end

    # Accurate Crystal 1.22.3 x86_64 ABI size in bytes.
    def self.abi_size_of(
      type_name : String,
      types : Hash(String, CIR::TypeDef)? = nil,
    ) : Int32
      layout_of(type_name, types, Set(String).new)[0]
    end

    def abi_size_of(type_name : String) : Int32
      MTAuditor.abi_size_of(type_name, @types_by_name)
    end

    # Returns {byte_size, alignment} for a Crystal type on x86_64 Linux.
    def self.layout_of(
      type_name : String,
      types : Hash(String, CIR::TypeDef)? = nil,
      visited : Set(String) = Set(String).new,
    ) : Tuple(Int32, Int32)
      t = type_name.strip
      return {8, 8} if t.empty? || t == "Unknown"

      # Handle unions and nilables (including `T?` and `(A | B)`).
      members = EscapeAnalyzer.unwrap_union_members(t)
      if members.size > 1
        return union_layout(members, types, visited)
      end

      single = members.first
      # Exact primitive sizes (empirically verified against Crystal 1.22.3 x86_64)
      case single
      when "Nil", "Void", "NoReturn"
        return {0, 1}
      when "Bool", "Int8", "UInt8"
        return {1, 1}
      when "Int16", "UInt16"
        return {2, 2}
      when "Int32", "UInt32", "Float32", "Char", "Symbol"
        return {4, 4}
      when "Int64", "UInt64", "Float64", "SizeT", "SSizeT"
        return {8, 8}
      when "Int128", "UInt128"
        return {16, 16}
      when "Time::Span", "Time::Instant", "UUID"
        return {16, 8}
      when "Time"
        return {24, 8}
      when "Bytes"
        return {16, 8}
      when "GC::ProfStats"
        return {96, 8}
      when "Tuple", "NamedTuple", "Union"
        # Unparameterized multi-word descriptor
        return {16, 8}
      end

      base = EscapeAnalyzer.base_type_name(single)
      return {16, 8} if base == "Slice"
      return {8, 8} if KNOWN_REF_BASES.includes?(base)

      if single.includes?('(') && single.ends_with?(')')
        inner = single[(base.size + 1)...-1]
        args = EscapeAnalyzer.split_top_level(inner, ',')
        case base
        when "Tuple"
          return struct_layout(args.map { |a| layout_of(a, types, visited) })
        when "NamedTuple"
          return struct_layout(args.map { |a| layout_of(a.split(':', 2).last.strip, types, visited) })
        when "StaticArray"
          if args.size == 2 && (count = args[1].strip.to_i?)
            elem_sz, elem_al = layout_of(args[0], types, visited)
            return {elem_sz * count, elem_al}
          end
        when "Range"
          if args.size == 2
            return struct_layout([
              layout_of(args[0], types, visited),
              layout_of(args[1], types, visited),
              {1, 1}, # @exclusive : Bool
            ])
          end
          return {24, 8}
        end
      end

      if base == "Range"
        return {24, 8}
      end

      if types && (td = types[single]? || types[base]?)
        if bs = td.byte_size
          align = bs >= 8 ? 8 : (bs >= 4 ? 4 : (bs >= 2 ? 2 : 1))
          return {bs, align}
        end
        case td.kind
        when CIR::TypeKind::Class, CIR::TypeKind::Module
          return {8, 8}
        when CIR::TypeKind::Enum
          return {4, 4}
        when CIR::TypeKind::Union
          if td.variants.size > 1
            return union_layout(td.variants, types, visited)
          end
          return {16, 8}
        when CIR::TypeKind::Struct
          if visited.includes?(td.name)
            return {8, 8}
          end
          next_visited = visited.dup
          next_visited << td.name
          field_layouts = td.fields.map do |f|
            if fbs = f.byte_size
              fal = fbs >= 8 ? 8 : (fbs >= 4 ? 4 : (fbs >= 2 ? 2 : 1))
              {fbs, fal}
            else
              layout_of(f.type_name, types, next_visited)
            end
          end
          return struct_layout(field_layouts)
        end
      end

      # Default for unknown types: pointer-sized reference (8 bytes on x86_64)
      {8, 8}
    end

    private def self.union_layout(
      members : Array(String),
      types : Hash(String, CIR::TypeDef)?,
      visited : Set(String),
    ) : Tuple(Int32, Int32)
      non_nil = members.reject { |m| m == "Nil" }
      return {0, 1} if non_nil.empty?

      all_refs = non_nil.all? { |m| reference_type?(m, types) }
      if all_refs
        # Crystal uses tagged pointers / null-pointer optimization on x86_64.
        return {8, 8}
      end

      # Value/mixed unions in Crystal 1.22.3 x86_64:
      # 8-byte aligned header slot + max member payload rounded up to 8 bytes.
      max_size = 0
      non_nil.each do |m|
        sz, _ = layout_of(m, types, visited)
        max_size = sz if sz > max_size
      end
      payload = round_up(max_size, 8)
      {8 + payload, 8}
    end

    private def self.struct_layout(fields : Array(Tuple(Int32, Int32))) : Tuple(Int32, Int32)
      return {0, 1} if fields.empty?
      offset = 0
      max_align = 1
      fields.each do |sz, al|
        al = 1 if al <= 0
        max_align = al if al > max_align
        offset = round_up(offset, al)
        offset += sz
      end
      {round_up(offset, max_align), max_align}
    end

    private def self.round_up(value : Int32, align : Int32) : Int32
      return value if align <= 1
      rem = value % align
      rem == 0 ? value : value + (align - rem)
    end

    private def self.reference_type?(
      type_name : String,
      types : Hash(String, CIR::TypeDef)?,
    ) : Bool
      t = type_name.strip
      return false if EscapeAnalyzer::PRIMITIVE_VALUE_TYPES.includes?(t)
      return false if KNOWN_MULTIWORD_TYPES.includes?(t)
      base = EscapeAnalyzer.base_type_name(t)
      return false if EscapeAnalyzer::PRIMITIVE_VALUE_TYPES.includes?(base)
      return false if KNOWN_MULTIWORD_TYPES.includes?(base)
      return true if KNOWN_REF_BASES.includes?(base)

      if types && (td = types[t]? || types[base]?)
        return td.kind == CIR::TypeKind::Class || td.kind == CIR::TypeKind::Module
      end

      false
    end

    # MT000: Channel / spawn alias after send
    private def emit_channel_alias_diagnostics(escape : EscapeResult) : Nil
      escape.alias_after_send.each do |finding|
        add_diagnostic(
          code: CODE_ALIAS_AFTER_SEND,
          severity: "error",
          message: finding.message,
          span: finding.use_span,
        )
      end
    end

    # MT001: Multi-word tearing on unsynchronized shared mutable @ivars
    private def audit_multiword_tearing(
      escape : EscapeResult,
      imm : ImmutabilityAnalyzer::Result,
      inherited : Hash(String, Set(String)),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      conf : ConfinementAnalyzer,
      mhp : MhpAnalyzer::Result,
    ) : Nil
      @mod.types.each do |td|
        next unless escape.shared_type?(td.name)
        next if td.immutable || td.annotations.includes?("Immutable")
        next if conf.confined_type?(td.name)

        td.fields.each do |field|
          next if field.immutable
          next unless escape.shared_ivar?(td.name, field.name)
          next if imm.effectively_immutable?(td.name, field.name)
          next unless mhp.may_race_ivar?(td.name, field.name)

          size = field.byte_size || abi_size_of(field.type_name)
          next unless multi_word_risk?(field.type_name, size)

          # Check if all accesses are properly synchronized by a lock.
          if ivar_fully_synchronized?(td.name, field, inherited, yield_locks)
            next
          end

          span = field.span || td.span
          guard_hint = if g = field.guarded_by
                         " (declared guarded_by #{g}, but accessed without holding #{g})"
                       else
                         ""
                       end
          add_diagnostic(
            code: CODE_MULTIWORD_TEAR,
            severity: "error",
            message: "unsynchronized shared mutable ivar #{td.name}##{field.name} : #{field.type_name} (#{size} bytes > 8) may tear under -Dpreview_mt#{guard_hint}",
            span: span,
          )
        end
      end
    end

    private def multi_word_risk?(type_name : String, byte_size : Int32) : Bool
      return true if byte_size > 8
      t = type_name.strip
      base = EscapeAnalyzer.base_type_name(t)
      # Unparameterized Tuple / NamedTuple / Union or Slice / Bytes / Time::Span / GC::ProfStats
      if t == "Tuple" || t == "NamedTuple" || t == "Union"
        return true
      end
      if KNOWN_MULTIWORD_TYPES.includes?(base) && base != "Tuple" && base != "NamedTuple" && base != "Union"
        return true
      end
      false
    end

    private def ivar_fully_synchronized?(
      owner : String,
      field : CIR::Field,
      inherited : Hash(String, Set(String)),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
    ) : Bool
      norm = EscapeAnalyzer.normalize_ivar(field.name)
      total_accesses = 0
      unsync_accesses = 0

      @mod.functions.each do |fn|
        next unless fn.owner == owner
        next if fn.name == "initialize"
        var_types, local_vars = collect_fn_var_types_and_locals(fn)
        counts = {0, 0}
        init_locks = inherited[fn.id]?.try(&.to_a) || [] of String
        t, u = count_ivar_accesses(fn, fn.body, var_types, local_vars, yield_locks, norm, field.guarded_by, init_locks, counts)
        total_accesses += t
        unsync_accesses += u
      end

      if field.guarded_by
        # Declared guarded_by protects the field unless an unsynchronized access exists.
        return unsync_accesses == 0
      end

      # Without guarded_by, consider synchronized only if there is at least one
      # access and every single access occurs inside a sync block.
      total_accesses > 0 && unsync_accesses == 0
    end

    private def count_ivar_accesses(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      local_vars : Set(String),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      target_ivar : String,
      required_lock : String?,
      active_locks : Array(String),
      counts : Tuple(Int32, Int32),
    ) : Tuple(Int32, Int32)
      total, unsync = counts
      stmts.each do |stmt|
        if stmt.kind == "sync"
          lock = stmt.lock_name || "@lock"
          total, unsync = count_ivar_accesses(fn, stmt.body, var_types, local_vars, yield_locks, target_ivar, required_lock, active_locks + [lock], {total, unsync})
          next
        end
        if stmt.kind == "spawn"
          total, unsync = count_ivar_accesses(fn, stmt.body, var_types, local_vars, yield_locks, target_ivar, required_lock, [] of String, {total, unsync})
          next
        end

        is_sync = lock_satisfied?(required_lock, active_locks)
        if t = stmt.target
          if EscapeAnalyzer.normalize_ivar(t) == target_ivar
            total += 1
            unsync += 1 unless is_sync
          end
        end
        if cond = stmt.cond
          total, unsync = count_ivar_accesses_expr(fn, cond, var_types, local_vars, yield_locks, target_ivar, required_lock, active_locks, {total, unsync})
        end
        if expr = stmt.expr
          total, unsync = count_ivar_accesses_expr(fn, expr, var_types, local_vars, yield_locks, target_ivar, required_lock, active_locks, {total, unsync})
        end
        total, unsync = count_ivar_accesses(fn, stmt.body, var_types, local_vars, yield_locks, target_ivar, required_lock, active_locks, {total, unsync})
        total, unsync = count_ivar_accesses(fn, stmt.else_body, var_types, local_vars, yield_locks, target_ivar, required_lock, active_locks, {total, unsync})
        total, unsync = count_ivar_accesses(fn, stmt.ensure_body, var_types, local_vars, yield_locks, target_ivar, required_lock, active_locks, {total, unsync})
      end
      {total, unsync}
    end

    private def count_ivar_accesses_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      local_vars : Set(String),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      target_ivar : String,
      required_lock : String?,
      active_locks : Array(String),
      counts : Tuple(Int32, Int32),
    ) : Tuple(Int32, Int32)
      total, unsync = counts
      is_sync = lock_satisfied?(required_lock, active_locks)
      if expr.kind == "ivar" && (name = expr.name)
        if EscapeAnalyzer.normalize_ivar(name) == target_ivar
          total += 1
          unsync += 1 unless is_sync
        end
      end
      if target = expr.target
        total, unsync = count_ivar_accesses_expr(fn, target, var_types, local_vars, yield_locks, target_ivar, required_lock, active_locks, {total, unsync})
      end
      is_spawn = expr.kind == "call" && expr.name == "spawn"
      arg_locks = is_spawn ? [] of String : active_locks
      expr.args.each do |arg|
        total, unsync = count_ivar_accesses_expr(fn, arg, var_types, local_vars, yield_locks, target_ivar, required_lock, arg_locks, {total, unsync})
      end
      if block = expr.inlined_block
        block_locks = if is_spawn
                        [] of String
                      else
                        extra = LockPropagation.resolve_block_locks(yield_locks, fn, expr, var_types, local_vars)
                        extra.empty? ? active_locks : active_locks + extra
                      end
        total, unsync = count_ivar_accesses(fn, block, var_types, local_vars, yield_locks, target_ivar, required_lock, block_locks, {total, unsync})
      end
      {total, unsync}
    end

    # MT002 (Collection race), MT003 (Hidden String cache race), MT004 (SSL duplex UB)
    private def audit_function_races(
      escape : EscapeResult,
      imm : ImmutabilityAnalyzer::Result,
      inherited : Hash(String, Set(String)),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      conf : ConfinementAnalyzer,
      mhp : MhpAnalyzer::Result,
    ) : Nil
      index_global_collections
      ssl_accesses = {} of String => Array(AccessSite)

      @mod.functions.each do |fn|
        next if fn.name == "initialize"
        var_types, local_vars = collect_fn_var_types_and_locals(fn)
        init_locks = inherited[fn.id]?.try(&.to_a) || [] of String
        walk_race_stmts(fn, fn.body, var_types, local_vars, yield_locks, escape, imm, conf, mhp, init_locks, in_spawn: false, ssl_accesses: ssl_accesses)
      end

      emit_ssl_duplex_diagnostics(ssl_accesses)
    end

    private def index_global_collections : Nil
      @global_getter_targets.clear
      @mutated_globals.clear

      # Pass 1: discover simple getter methods returning mutable global/cvar/const collections.
      @mod.functions.each do |fn|
        next if fn.name == "initialize" || fn.body.empty?
        if target = extract_global_collection_return(fn.body.last)
          base_id = fn.id.split('@', 2).first
          @global_getter_targets[base_id] = target
          @global_getter_targets["#{fn.owner}.#{fn.name}"] = target unless fn.owner.empty?
          @global_getter_targets["#{fn.owner}##{fn.name}"] = target unless fn.owner.empty?
        end
      end

      # Pass 2: record every global/cvar/const collection that is written or mutated.
      @mod.functions.each do |fn|
        scan_mutated_globals_stmts(fn, fn.body)
      end
    end

    private def extract_global_collection_return(stmt : CIR::Stmt) : Tuple(String, String)?
      case stmt.kind
      when "return", "expr"
        if expr = stmt.expr
          return global_collection_from_expr(expr)
        end
      when "if"
        stmt.body.last?.try do |s|
          if found = extract_global_collection_return(s)
            return found
          end
        end
        stmt.else_body.last?.try do |s|
          if found = extract_global_collection_return(s)
            return found
          end
        end
      end
      nil
    end

    private def global_collection_from_expr(expr : CIR::Expr) : Tuple(String, String)?
      tname = expr.type_name
      return nil if tname.empty? || tname == "Unknown" || tname.ends_with?(".class")
      base = EscapeAnalyzer.base_type_name(tname)
      return nil unless GLOBAL_MUTABLE_COLLECTIONS.includes?(base)

      case expr.kind
      when "cvar", "global"
        name = expr.name || return nil
        return {name, tname}
      when "path", "const"
        name = expr.name || return nil
        return {"const:#{name}", tname}
      when "assign_expr"
        if name = expr.name
          return {name, tname} if name.starts_with?("@@") || name.starts_with?('$')
        end
      when "block"
        if first = expr.inlined_block.try(&.first?)
          if first.kind.in?("assign", "ivar_assign") && (name = first.target)
            return {name, tname} if name.starts_with?("@@") || name.starts_with?('$')
          end
        end
      end
      nil
    end

    private def scan_mutated_globals_stmts(fn : CIR::Function, stmts : Array(CIR::Stmt)) : Nil
      stmts.each do |stmt|
        if target = stmt.target
          if target.starts_with?("@@") || target.starts_with?('$')
            @mutated_globals << target
          end
        end
        if cond = stmt.cond
          scan_mutated_globals_expr(fn, cond)
        end
        if expr = stmt.expr
          scan_mutated_globals_expr(fn, expr)
        end
        scan_mutated_globals_stmts(fn, stmt.body)
        scan_mutated_globals_stmts(fn, stmt.else_body)
        scan_mutated_globals_stmts(fn, stmt.ensure_body)
      end
    end

    private def scan_mutated_globals_expr(fn : CIR::Function, expr : CIR::Expr) : Nil
      if (expr.kind == "call" || expr.kind == "prim") && (mname = expr.name) && mname != "new"
        recv = expr.target || (expr.kind == "prim" ? expr.args.first? : nil)
        if recv && !MhpAnalyzer::PURE_READ_METHODS.includes?(mname)
          if ginfo = resolve_global_collection_target(fn, recv)
            @mutated_globals << ginfo[0]
          end
        end
      end
      if target = expr.target
        scan_mutated_globals_expr(fn, target)
      end
      expr.args.each { |arg| scan_mutated_globals_expr(fn, arg) }
      if block = expr.inlined_block
        scan_mutated_globals_stmts(fn, block)
      end
    end

    private def resolve_global_collection_target(fn : CIR::Function, target : CIR::Expr) : Tuple(String, String)?
      if direct = global_collection_from_expr(target)
        return direct
      end
      if target.kind == "call" && (mname = target.name)
        if obj = target.target
          owner = if obj.kind == "var" && obj.name == "self" && !fn.owner.empty?
                    fn.owner
                  elsif obj.kind.in?("path", "const") && (oname = obj.name)
                    oname
                  elsif !obj.type_name.empty? && obj.type_name != "Unknown"
                    obj.type_name.rchop(".class").rchop(":Module")
                  else
                    fn.owner
                  end
          unless owner.empty?
            return @global_getter_targets["#{owner}.#{mname}"]? || @global_getter_targets["#{owner}##{mname}"]?
          end
        elsif !fn.owner.empty?
          return @global_getter_targets["#{fn.owner}.#{mname}"]? || @global_getter_targets["#{fn.owner}##{mname}"]?
        end
      end
      nil
    end

    private def walk_race_stmts(
      fn : CIR::Function,
      stmts : Array(CIR::Stmt),
      var_types : Hash(String, String),
      local_vars : Set(String),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      escape : EscapeResult,
      imm : ImmutabilityAnalyzer::Result,
      conf : ConfinementAnalyzer,
      mhp : MhpAnalyzer::Result,
      active_locks : Array(String),
      in_spawn : Bool,
      ssl_accesses : Hash(String, Array(AccessSite)),
    ) : Nil
      stmts.each do |stmt|
        case stmt.kind
        when "sync"
          lock = stmt.lock_name || "@lock"
          walk_race_stmts(fn, stmt.body, var_types, local_vars, yield_locks, escape, imm, conf, mhp, active_locks + [lock], in_spawn: in_spawn, ssl_accesses: ssl_accesses)
          next
        when "spawn"
          walk_race_stmts(fn, stmt.body, var_types, local_vars, yield_locks, escape, imm, conf, mhp, [] of String, in_spawn: true, ssl_accesses: ssl_accesses)
          next
        end

        if cond = stmt.cond
          walk_race_expr(fn, cond, var_types, local_vars, yield_locks, escape, imm, conf, mhp, active_locks, in_spawn: in_spawn, ssl_accesses: ssl_accesses)
        end
        if expr = stmt.expr
          walk_race_expr(fn, expr, var_types, local_vars, yield_locks, escape, imm, conf, mhp, active_locks, in_spawn: in_spawn, ssl_accesses: ssl_accesses)
        end
        walk_race_stmts(fn, stmt.body, var_types, local_vars, yield_locks, escape, imm, conf, mhp, active_locks, in_spawn: in_spawn, ssl_accesses: ssl_accesses)
        walk_race_stmts(fn, stmt.else_body, var_types, local_vars, yield_locks, escape, imm, conf, mhp, active_locks, in_spawn: in_spawn, ssl_accesses: ssl_accesses)
        walk_race_stmts(fn, stmt.ensure_body, var_types, local_vars, yield_locks, escape, imm, conf, mhp, active_locks, in_spawn: in_spawn, ssl_accesses: ssl_accesses)
      end
    end

    private def walk_race_expr(
      fn : CIR::Function,
      expr : CIR::Expr,
      var_types : Hash(String, String),
      local_vars : Set(String),
      yield_locks : Hash(Tuple(String, String), YieldLockSummary),
      escape : EscapeResult,
      imm : ImmutabilityAnalyzer::Result,
      conf : ConfinementAnalyzer,
      mhp : MhpAnalyzer::Result,
      active_locks : Array(String),
      in_spawn : Bool,
      ssl_accesses : Hash(String, Array(AccessSite)),
    ) : Nil
      is_spawn = expr.kind == "call" && expr.name == "spawn"

      if target = expr.target
        method_name = expr.name || ""
        if expr.kind == "call" || expr.kind == "prim"
          check_receiver_race(fn, target, method_name, expr.span, var_types, escape, imm, conf, mhp, active_locks, in_spawn, ssl_accesses)
        end
        walk_race_expr(fn, target, var_types, local_vars, yield_locks, escape, imm, conf, mhp, active_locks, in_spawn: in_spawn, ssl_accesses: ssl_accesses)
      end

      expr.args.each do |arg|
        arg_locks = is_spawn ? [] of String : active_locks
        walk_race_expr(fn, arg, var_types, local_vars, yield_locks, escape, imm, conf, mhp, arg_locks, in_spawn: in_spawn, ssl_accesses: ssl_accesses)
      end

      if block = expr.inlined_block
        block_locks = if is_spawn
                        [] of String
                      else
                        extra = LockPropagation.resolve_block_locks(yield_locks, fn, expr, var_types, local_vars)
                        extra.empty? ? active_locks : active_locks + extra
                      end
        walk_race_stmts(fn, block, var_types, local_vars, yield_locks, escape, imm, conf, mhp, block_locks, in_spawn: in_spawn || is_spawn, ssl_accesses: ssl_accesses)
      end
    end

    private def check_receiver_race(
      fn : CIR::Function,
      target : CIR::Expr,
      method_name : String,
      call_span : CIR::Span,
      var_types : Hash(String, String),
      escape : EscapeResult,
      imm : ImmutabilityAnalyzer::Result,
      conf : ConfinementAnalyzer,
      mhp : MhpAnalyzer::Result,
      active_locks : Array(String),
      in_spawn : Bool,
      ssl_accesses : Hash(String, Array(AccessSite)),
    ) : Nil
      return if method_name.empty? || method_name == "new"

      is_local_alloc = target.kind == "var" && (vname = target.name) && mhp.local_alloc_fiber_local?(fn.id, vname)

      recv_info = resolve_shared_receiver(fn, target, var_types, escape, in_spawn)
      return unless recv_info

      recv_key, recv_type, required_lock = recv_info
      base = EscapeAnalyzer.base_type_name(recv_type)
      is_sync = lock_satisfied?(required_lock, active_locks)
      is_global_key = recv_key.starts_with?("@@") || recv_key.starts_with?('$') || recv_key.starts_with?("const:")

      # MT002: Unsynchronized shared Hash, Deque, Set, Radix::Tree (or mutated global Array) read/iteration/write
      if is_global_key
        if GLOBAL_MUTABLE_COLLECTIONS.includes?(base) && @mutated_globals.includes?(recv_key)
          unless is_sync || is_local_alloc
            add_diagnostic(
              code: CODE_COLLECTION_RACE,
              severity: "error",
              message: "unsynchronized #{base}##{method_name} on shared #{recv_key} without a lock (data race under -Dpreview_mt)",
              span: call_span,
            )
          end
        end
      elsif UNSAFE_COLLECTIONS.includes?(base)
        owner_part, member_part = split_ivar_key(recv_key)
        is_ivar_key = !owner_part.empty? && member_part.starts_with?('@')
        is_confined_ivar = is_ivar_key && conf.confined_type?(owner_part) && !in_spawn
        is_mhp_safe_ivar = is_ivar_key && !mhp.may_race_ivar?(owner_part, member_part)
        unless is_sync || is_local_alloc || imm.readonly_collections.includes?(recv_key) || is_confined_ivar || is_mhp_safe_ivar
          guard_hint = required_lock ? " without holding #{required_lock}" : " without a lock"
          add_diagnostic(
            code: CODE_COLLECTION_RACE,
            severity: "error",
            message: "unsynchronized #{base}##{method_name} on shared #{recv_key}#{guard_hint} (data race under -Dpreview_mt)",
            span: call_span,
          )
        end
      end

      # MT003: Hidden non-atomic stdlib cache (e.g. String#size mutating @length)
      if base == "String" && STRING_CACHE_METHODS.includes?(method_name)
        unless is_sync || is_local_alloc
          add_diagnostic(
            code: CODE_HIDDEN_CACHE,
            severity: "warning",
            message: "String##{method_name} lazily mutates hidden non-atomic @length cache on shared #{recv_key} under -Dpreview_mt",
            span: call_span,
          )
        end
      end

      # MT004: Record OpenSSL::SSL::Socket reads and writes for duplex audit
      if ssl_socket_type?(recv_type) && (SSL_READ_METHODS.includes?(method_name) || SSL_WRITE_METHODS.includes?(method_name))
        site = AccessSite.new(
          owner: fn.owner,
          ivar_name: target.kind == "ivar" ? target.name : nil,
          var_name: target.kind == "var" ? target.name : nil,
          type_name: recv_type,
          method_name: method_name,
          function_id: fn.id,
          synchronized: is_sync,
          in_spawn: in_spawn,
          span: call_span,
        )
        (ssl_accesses[recv_key] ||= [] of AccessSite) << site
      end
    end

    private def emit_ssl_duplex_diagnostics(ssl_accesses : Hash(String, Array(AccessSite))) : Nil
      ssl_accesses.each do |recv_key, sites|
        reads = sites.select { |s| SSL_READ_METHODS.includes?(s.method_name) }
        writes = sites.select { |s| SSL_WRITE_METHODS.includes?(s.method_name) }
        next if reads.empty? || writes.empty?

        unsync_reads = reads.reject(&.synchronized)
        unsync_writes = writes.reject(&.synchronized)
        next if unsync_reads.empty? && unsync_writes.empty?

        # Duplex UB exists when at least one side is unsynchronized on a shared
        # OpenSSL::SSL::Socket across reads and writes.
        offenders = unsync_reads + unsync_writes
        offenders.each do |site|
          kind = SSL_READ_METHODS.includes?(site.method_name) ? "read" : "write"
          add_diagnostic(
            code: CODE_FFI_DUPLEX_UB,
            severity: "error",
            message: "unsynchronized duplex #{kind} (#{site.method_name}) on shared OpenSSL::SSL::Socket #{recv_key} across concurrent paths causes FFI UB; guard both reads and writes with a mutex",
            span: site.span,
          )
        end
      end
    end

    # Resolves whether `target` refers to a Shared receiver (ivar, cvar, global,
    # constant mutable collection, getter of a global collection, escaped local,
    # or local alias of a shared ivar). Returns `{display_key, type_name, required_lock}`
    # or `nil` if FiberLocal.
    private def resolve_shared_receiver(
      fn : CIR::Function,
      target : CIR::Expr,
      var_types : Hash(String, String),
      escape : EscapeResult,
      in_spawn : Bool,
    ) : Tuple(String, String, String?)?
      case target.kind
      when "ivar"
        name = target.name || return nil
        norm = EscapeAnalyzer.normalize_ivar(name)
        is_shared = escape.shared_ivar?(fn.owner, norm) || in_spawn
        return nil unless is_shared

        field = find_field(fn.owner, norm)
        tname = resolve_type(target.type_name, field.try(&.type_name) || var_types[norm]?)
        key = EscapeAnalyzer.ivar_key(fn.owner, norm)
        return {key, tname, field.try(&.guarded_by)}
      when "var"
        name = target.name || return nil
        if ivar_key = escape.shared_ivar_alias?(fn.id, name)
          owner, iname = split_ivar_key(ivar_key)
          field = find_field(owner, iname)
          tname = resolve_type(target.type_name, field.try(&.type_name) || var_types[name]?)
          return {ivar_key, tname, field.try(&.guarded_by)}
        end
        if escape.escaped_local?(fn.id, name)
          tname = resolve_type(target.type_name, var_types[name]?)
          return {"#{fn.id}:#{name}", tname, nil}
        end
        nil
      when "cvar", "global"
        name = target.name || target.kind
        tname = resolve_type(target.type_name, var_types[name]?)
        return {name, tname, nil}
      when "path", "const"
        if ginfo = global_collection_from_expr(target)
          return {ginfo[0], ginfo[1], nil}
        end
        nil
      when "call"
        if ginfo = resolve_global_collection_target(fn, target)
          return {ginfo[0], ginfo[1], nil}
        end
        nil
      else
        if name = target.name
          if name.starts_with?("@@") || name.starts_with?('$')
            tname = resolve_type(target.type_name, var_types[name]?)
            return {name, tname, nil}
          end
        end
        nil
      end
    end

    private def ssl_socket_type?(type_name : String) : Bool
      EscapeAnalyzer.unwrap_union_members(type_name).any? do |m|
        base = EscapeAnalyzer.base_type_name(m)
        base == "OpenSSL::SSL::Socket" || base.starts_with?("OpenSSL::SSL::Socket::")
      end
    end

    private def lock_satisfied?(required_lock : String?, active_locks : Array(String)) : Bool
      return false if active_locks.empty?
      if req = required_lock
        norm_req = LockGraph.normalize_lock_name(req)
        active_locks.any? { |l| LockGraph.normalize_lock_name(l) == norm_req }
      else
        true
      end
    end

    private def collect_fn_var_types_and_locals(fn : CIR::Function) : Tuple(Hash(String, String), Set(String))
      types = {} of String => String
      locals = Set(String).new
      fn.params.each do |p|
        locals << p.name unless p.name.starts_with?('@')
        types[p.name] = p.type_name unless p.type_name.empty? || p.type_name == "Unknown"
      end
      if td = @types_by_name[fn.owner]?
        td.fields.each do |f|
          types[EscapeAnalyzer.normalize_ivar(f.name)] = f.type_name unless f.type_name.empty? || f.type_name == "Unknown"
        end
      end
      scan_fn_var_types_and_locals(fn.body, types, locals)
      {types, locals}
    end

    private def scan_fn_var_types_and_locals(stmts : Array(CIR::Stmt), types : Hash(String, String), locals : Set(String)) : Nil
      stmts.each do |stmt|
        if target = stmt.target
          if stmt.kind == "assign" && !target.starts_with?('@') && !target.starts_with?('$')
            locals << target
          end
          if expr = stmt.expr
            if !expr.type_name.empty? && expr.type_name != "Unknown"
              types[target] ||= expr.type_name
            end
          end
        end
        if cond = stmt.cond
          scan_fn_expr_var_types_and_locals(cond, types, locals)
        end
        if expr = stmt.expr
          scan_fn_expr_var_types_and_locals(expr, types, locals)
        end
        scan_fn_var_types_and_locals(stmt.body, types, locals)
        scan_fn_var_types_and_locals(stmt.else_body, types, locals)
        scan_fn_var_types_and_locals(stmt.ensure_body, types, locals)
      end
    end

    private def scan_fn_expr_var_types_and_locals(expr : CIR::Expr, types : Hash(String, String), locals : Set(String)) : Nil
      if target = expr.target
        scan_fn_expr_var_types_and_locals(target, types, locals)
      end
      expr.args.each do |arg|
        scan_fn_expr_var_types_and_locals(arg, types, locals)
      end
      if block = expr.inlined_block
        scan_fn_var_types_and_locals(block, types, locals)
      end
    end

    private def resolve_type(primary : String, fallback : String?) : String
      if !primary.empty? && primary != "Unknown"
        primary
      else
        fallback || primary
      end
    end

    private def find_field(owner : String, ivar_name : String) : CIR::Field?
      td = @types_by_name[owner]?
      return nil unless td
      norm = EscapeAnalyzer.normalize_ivar(ivar_name)
      td.fields.find { |f| EscapeAnalyzer.normalize_ivar(f.name) == norm }
    end

    private def split_ivar_key(key : String) : Tuple(String, String)
      if idx = key.index('#')
        {key[0...idx], key[(idx + 1)..]}
      else
        {"", key}
      end
    end

    private def add_diagnostic(code : String, severity : String, message : String, span : CIR::Span) : Nil
      key = {code, span.file, span.line, span.column, message}
      return if @seen_diags.includes?(key)
      @seen_diags << key
      @diagnostics << CIR::Diagnostic.new(
        code: code,
        severity: severity,
        message: message,
        span: span,
      )
    end
  end
end
