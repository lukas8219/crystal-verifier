require "compiler/crystal/annotatable"
require "compiler/crystal/program"
require "compiler/crystal/config"
require "compiler/crystal/crystal_path"
require "compiler/crystal/error"
require "compiler/crystal/exception"
require "compiler/crystal/formatter"
require "compiler/crystal/macros"
require "compiler/crystal/progress_tracker"
require "compiler/crystal/semantic"
require "compiler/crystal/syntax"
require "compiler/crystal/util"
require "compiler/crystal/warnings"
require "compiler/crystal/tools/dependencies"

# Minimal shim so compiler.cr compiles without requiring command.cr -> tools/doc (markd).
class Crystal::Command
  enum Exit
    OK             = 0
    FAILURE        = 1
    USAGE_ERROR    = 1
    CODE_ERROR     = 1
    SOFTWARE_ERROR = 1
  end
end

require "compiler/crystal/compiler"
require "compiler/crystal/semantic/*"
require "compiler/crystal/macros/*"
require "compiler/crystal/codegen/*"

module CrystalVerifier::Frontend
  class InstantiatedDefCollector < Crystal::Visitor
    getter defs_by_name : Hash(String, Array(Crystal::Def))

    def initialize
      @defs_by_name = Hash(String, Array(Crystal::Def)).new { |h, k| h[k] = [] of Crystal::Def }
      @seen = Set(UInt64).new
    end

    def visit(node : Crystal::ASTNode)
      true
    end

    def visit(node : Crystal::Call)
      if expanded = node.expanded
        expanded.accept(self)
      end
      if tdefs = node.target_defs
        tdefs.each do |td|
          key = td.object_id
          next if @seen.includes?(key)
          @seen << key
          @defs_by_name[td.name] << td
          td.body.accept(self)
        end
      end
      true
    end
  end

  struct AnalysisResult
    getter program : Crystal::Program
    getter node : Crystal::ASTNode
    getter entrypoint : String

    def initialize(@program : Crystal::Program, @node : Crystal::ASTNode, @entrypoint : String)
    end

    def instantiated_defs(name : String) : Array(Crystal::Def)
      collector = InstantiatedDefCollector.new
      @node.accept(collector)
      collector.defs_by_name[name]? || [] of Crystal::Def
    end
  end

  # Runs Crystal 1.22.3's full closed-world semantic analysis pass
  # (Program#semantic(node, cleanup: true), including MainVisitor and CleanupTransformer)
  # with no LLVM codegen.
  #
  # Never use top_level_semantic alone (leaves Def#body ASTNode#type? == nil) and never
  # pass an isolated domain file instead of the application root entrypoint.
  def self.resolve_crystal_path(root_entrypoint : String, crystal_path : String? = nil) : String
    return crystal_path if crystal_path && !crystal_path.empty?
    if env_cp = ENV["CRYSTAL_PATH"]?
      return env_cp unless env_cp.empty?
    end
    base = begin
      io = IO::Memory.new
      st = Process.run("crystal", ["env", "CRYSTAL_PATH"], output: io, error: Process::Redirect::Close)
      st.success? ? io.to_s.strip : "/usr/share/crystal/src"
    rescue
      "/usr/share/crystal/src"
    end
    base = "/usr/share/crystal/src" if base.empty?

    dir = File.dirname(File.expand_path(root_entrypoint))
    4.times do
      lib_dir = File.join(dir, "lib")
      if Dir.exists?(lib_dir) && !base.split(':').includes?(lib_dir)
        return "#{lib_dir}:#{base}"
      end
      parent = File.dirname(dir)
      break if parent == dir
      dir = parent
    end
    base
  end

  def self.analyze_closed_world(
    root_entrypoint : String,
    crystal_path : String? = nil,
    flags : Array(String) = [] of String,
  ) : AnalysisResult
    abs_entry = File.expand_path(root_entrypoint)
    prev_crystal_path = ENV["CRYSTAL_PATH"]?
    resolved_path = resolve_crystal_path(abs_entry, crystal_path)
    begin
      ENV["CRYSTAL_PATH"] = resolved_path

      compiler = Crystal::Compiler.new
      compiler.no_codegen = true
      compiler.no_cleanup = false
      flags.each { |f| compiler.flags << f }

      sources = [Crystal::Compiler::Source.new(abs_entry, File.read(abs_entry))]
      result = compiler.compile(sources, "crystal-verifier-noop")
      AnalysisResult.new(result.program, result.node, abs_entry)
    ensure
      if prev_crystal_path
        ENV["CRYSTAL_PATH"] = prev_crystal_path
      else
        ENV.delete("CRYSTAL_PATH")
      end
    end
  end
end
