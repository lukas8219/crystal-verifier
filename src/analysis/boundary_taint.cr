require "../cir"
require "../backend/vcgen"
require "../frontend/manifest"

module CrystalVerifier::Analysis
  # Trust-boundary taint analyzer distinguishing external/untrusted input paths
  # (`A_external`, priority hint `P1-P2`) from internal-only arithmetic
  # (`B_internal`, priority hint `P3-P4`).
  module BoundaryTaint
    DEFAULT_EXTERNAL_TYPES = Set{
      "HTTP::Server::Context",
      "HTTP::Request",
      "HTTP::Params",
      "HTTP::Headers",
      "JSON::Any",
      "JSON::PullParser",
      "YAML::Any",
      "URI",
      "IO",
      "IO::Buffered",
      "Socket",
      "TCPSocket",
      "UDPSocket",
      "UNIXSocket",
      "Bytes",
      "Slice(UInt8)",
      "AMQ::Protocol::Frame",
      "MQTT::Protocol::Packet",
    }

    DEFAULT_EXTERNAL_METHODS = [
      "*#from_json*",
      "*#from_yaml*",
      "*#parse*",
      "*#read_from*",
      "*#handle_request*",
      "*#call",
    ]

    struct Result
      property external_functions : Set(String)
      property reasons : Hash(String, String)

      def initialize(
        @external_functions : Set(String),
        @reasons : Hash(String, String),
      )
      end

      def external?(fn_id : String) : Bool
        @external_functions.includes?(fn_id)
      end
    end

    def self.analyze(
      mod : CIR::Module,
      manifest : Frontend::Manifest? = nil,
      hops : Int32 = 2,
    ) : Result
      ext_types = DEFAULT_EXTERNAL_TYPES.dup
      ext_methods = DEFAULT_EXTERNAL_METHODS.dup
      if m = manifest
        m.boundary_external_types.each { |t| ext_types << t }
        m.boundary_external_methods.each { |pat| ext_methods << pat }
      end

      external = Set(String).new
      reasons = {} of String => String

      # Pass 1: direct boundary roots (parameter types, method patterns, external calls).
      mod.functions.each do |fn|
        if matched = fn.params.find { |p| matches_external_type?(p.type_name, ext_types) }
          external << fn.id
          reasons[fn.id] = "external param #{matched.name}:#{matched.type_name}"
          next
        end
        if ext_methods.any? { |pat| glob_match?(fn.id, pat) }
          external << fn.id
          reasons[fn.id] = "external boundary method"
          next
        end
        if matched_call = fn.calls.find { |c| ext_methods.any? { |pat| glob_match?(c, pat) } }
          external << fn.id
          reasons[fn.id] = "calls external #{matched_call}"
          next
        end
      end

      # Pass 2: propagate taint up to `hops` levels along call edges (caller -> callee
      # and callee-reads-external -> caller).
      by_id = {} of String => CIR::Function
      mod.functions.each { |fn| by_id[fn.id] = fn }
      by_short = Hash(String, Array(String)).new { |h, k| h[k] = [] of String }
      mod.functions.each { |fn| by_short[fn.name] << fn.id }

      hops.times do
        newly_tainted = [] of Tuple(String, String)
        mod.functions.each do |fn|
          next unless external.includes?(fn.id)
          fn.calls.each do |callee_ref|
            targets = resolve_callees(callee_ref, by_id, by_short)
            targets.each do |tid|
              next if external.includes?(tid)
              newly_tainted << {tid, "called from external #{fn.id}"}
            end
          end
        end
        break if newly_tainted.empty?
        newly_tainted.each do |(tid, why)|
          external << tid
          reasons[tid] = why
        end
      end

      Result.new(external, reasons)
    end

    def self.annotate!(
      obligations : Array(Backend::VCGen::VCObligation),
      result : Result,
    ) : Nil
      obligations.each_with_index do |ob, i|
        if result.external?(ob.fn_id)
          ob.tier = "A_external"
          ob.priority_hint = "P1-P2"
        else
          ob.tier = "B_internal"
          ob.priority_hint = "P3-P4"
        end
        obligations[i] = ob
      end
    end

    def self.sort_gaps(gaps : Array(Backend::VCGen::GapEntry)) : Array(Backend::VCGen::GapEntry)
      gaps.sort_by do |g|
        tier_rank = g.tier == "A_external" ? 0 : 1
        {tier_rank, g.file, g.line, g.column, g.vc_id}
      end
    end

    private def self.matches_external_type?(type_name : String, ext_types : Set(String)) : Bool
      return true if ext_types.includes?(type_name)
      base = type_name.split('(', 2).first.strip
      return true if ext_types.includes?(base)
      if type_name.includes?(" | ")
        return type_name.strip('(').strip(')').split(" | ").any? { |m| matches_external_type?(m.strip, ext_types) }
      end
      false
    end

    private def self.resolve_callees(
      ref : String,
      by_id : Hash(String, CIR::Function),
      by_short : Hash(String, Array(String)),
    ) : Array(String)
      return [ref] if by_id.has_key?(ref)
      if idx = ref.rindex('#')
        short = ref[(idx + 1)..]
        return by_short[short]? || [] of String
      end
      by_short[ref]? || [] of String
    end

    private def self.glob_match?(text : String, pattern : String) : Bool
      escaped = Regex.escape(pattern).gsub("\\*", ".*")
      Regex.new("\\A#{escaped}\\z").matches?(text)
    end
  end
end
