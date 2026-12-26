require "json"
require "file_utils"
require "time"

module CrystalVerifier::Lifecycle
  struct FeedbackEntry
    include JSON::Serializable

    property fingerprint : String
    property verdict : String
    property rule_id : String
    property state_root : String
    property repo : String
    property actor : String
    property note : String
    property updated_at : String

    def initialize(
      @fingerprint : String,
      @verdict : String,
      @rule_id : String = "",
      @state_root : String = "",
      @repo : String = "",
      @actor : String = "human",
      @note : String = "",
      @updated_at : String = Time.utc.to_rfc3339,
    )
    end
  end

  struct FeedbackFile
    include JSON::Serializable

    property version : String
    property entries : Array(FeedbackEntry)

    def initialize(@entries : Array(FeedbackEntry) = [] of FeedbackEntry, @version : String = "1.0")
    end
  end

  struct FeedbackStats
    include JSON::Serializable

    property total_entries : Int32
    property by_verdict : Hash(String, Int32)
    property by_rule : Hash(String, Int32)
    property tp_count : Int32
    property fp_count : Int32
    property observed_precision_pct : Float64
    property top_fp_buckets : Array(Hash(String, JSON::Any))
    property learned_tool_improvements : Array(String)

    def initialize(
      @total_entries : Int32,
      @by_verdict : Hash(String, Int32),
      @by_rule : Hash(String, Int32),
      @tp_count : Int32,
      @fp_count : Int32,
      @observed_precision_pct : Float64,
      @top_fp_buckets : Array(Hash(String, JSON::Any)),
      @learned_tool_improvements : Array(String),
    )
    end
  end

  # Persistent triage feedback memory (`.teinaguard-feedback.json`) keyed by
  # line-insensitive SHA-256 fingerprint so humans and AI agents can suppress
  # confirmed false positives and surface recurring FP buckets in daily CI.
  class FeedbackStore
    VALID_VERDICTS = Set{
      "tp", "fp_boot", "fp_move", "fp_wrapper", "fp_dead", "fp_alias", "fp_vc", "fp_other", "wontfix", "fixed",
    }

    SUPPRESSING_VERDICTS = Set{
      "fp_boot", "fp_move", "fp_wrapper", "fp_dead", "fp_alias", "fp_vc", "fp_other", "wontfix",
    }

    FP_VERDICTS = Set{
      "fp_boot", "fp_move", "fp_wrapper", "fp_dead", "fp_alias", "fp_vc", "fp_other",
    }

    getter path : String
    getter entries_by_fp : Hash(String, FeedbackEntry)

    def initialize(@path : String, @entries_by_fp = {} of String => FeedbackEntry)
    end

    def self.load(path : String) : FeedbackStore
      return new(path) unless File.exists?(path)
      raw = File.read(path).strip
      return new(path) if raw.empty?
      parsed = FeedbackFile.from_json(raw)
      map = {} of String => FeedbackEntry
      parsed.entries.each { |e| map[e.fingerprint] = e }
      new(path, map)
    end

    def save : Nil
      sorted = @entries_by_fp.values.sort_by { |e| {e.rule_id, e.state_root, e.fingerprint} }
      file = FeedbackFile.new(entries: sorted)
      Dir.mkdir_p(File.dirname(File.expand_path(@path)))
      File.write(@path, file.to_pretty_json + "\n")
    end

    def record(
      fingerprint : String,
      verdict : String,
      rule_id : String = "",
      state_root : String = "",
      repo : String = "",
      actor : String = "human",
      note : String = "",
    ) : FeedbackEntry
      norm_verdict = verdict.strip.downcase
      unless VALID_VERDICTS.includes?(norm_verdict)
        raise ArgumentError.new("Invalid verdict `#{verdict}`. Allowed: #{VALID_VERDICTS.to_a.sort.join(", ")}")
      end
      norm_actor = actor.strip.downcase
      unless norm_actor.in?("human", "agent")
        raise ArgumentError.new("Invalid actor `#{actor}`. Allowed: human, agent")
      end
      entry = FeedbackEntry.new(
        fingerprint: fingerprint.strip,
        verdict: norm_verdict,
        rule_id: rule_id.strip,
        state_root: state_root.strip,
        repo: repo.strip,
        actor: norm_actor,
        note: note.strip,
        updated_at: Time.utc.to_rfc3339,
      )
      @entries_by_fp[entry.fingerprint] = entry
      entry
    end

    def suppressed?(fingerprint : String) : Bool
      if entry = @entries_by_fp[fingerprint]?
        SUPPRESSING_VERDICTS.includes?(entry.verdict)
      else
        false
      end
    end

    def suppressed_fingerprints : Set(String)
      set = Set(String).new
      @entries_by_fp.each do |fp, e|
        set << fp if SUPPRESSING_VERDICTS.includes?(e.verdict)
      end
      set
    end

    def list(verdict : String? = nil, rule_id : String? = nil) : Array(FeedbackEntry)
      @entries_by_fp.values.select do |e|
        next false if verdict && !verdict.empty? && e.verdict != verdict.downcase
        next false if rule_id && !rule_id.empty? && e.rule_id != rule_id.upcase
        true
      end.sort_by { |e| {e.rule_id, e.verdict, e.state_root, e.fingerprint} }
    end

    def stats(rule_overrides : Hash(String, String)? = nil) : FeedbackStats
      by_verdict = Hash(String, Int32).new(0)
      by_rule = Hash(String, Int32).new(0)
      fp_buckets = Hash(Tuple(String, String), Int32).new(0)
      tp_count = 0
      fp_count = 0

      @entries_by_fp.each_value do |e|
        eff_rule = e.rule_id.empty? ? (rule_overrides.try(&.[e.fingerprint]?) || "UNKNOWN") : e.rule_id
        by_verdict[e.verdict] += 1
        by_rule[eff_rule] += 1
        if e.verdict == "tp" || e.verdict == "fixed"
          tp_count += 1
        elsif FP_VERDICTS.includes?(e.verdict)
          fp_count += 1
          fp_buckets[{eff_rule, e.verdict}] += 1
        end
      end

      denom = tp_count + fp_count
      precision = denom > 0 ? ((tp_count.to_f64 / denom.to_f64) * 100.0).round(1) : 0.0

      sorted_buckets = fp_buckets.to_a.sort_by { |kv| {-kv[1], kv[0][0], kv[0][1]} }
      top_buckets = sorted_buckets.first(10).map do |((rule, verd), count)|
        {
          "rule_id" => JSON::Any.new(rule),
          "verdict" => JSON::Any.new(verd),
          "count"   => JSON::Any.new(count.to_i64),
        }
      end

      improvements = [] of String
      sorted_buckets.each do |(rule, verd), count|
        hint = case verd
               when "fp_boot"
                 "Extend PreConcurrencyBoot barrier partitioning for recurring `#{rule}` boot-phase writes (#{count}x)."
               when "fp_move"
                 "Refine region-isolation / ownership transfer tracking for linear moves in `#{rule}` (#{count}x)."
               when "fp_vc"
                 "Refine VCGen bitwidth, type inference, or path-guard precision for `#{rule}` (#{count}x)."
               when "fp_wrapper"
                 if rule == "BUG002"
                   "Expand path-sensitive nil-guard, short-circuit, and non-nil return tracking for `#{rule}` (#{count}x)."
                 elsif rule.starts_with?("VC_")
                   "Improve VCGen precondition and operand-type inference for `#{rule}` (#{count}x)."
                 else
                   "Recognize custom lock/sync wrapper patterns causing `#{rule}` false alarms (#{count}x)."
                 end
               when "fp_dead"
                 "Expand closed-world root-reachability pruning for unreachable `#{rule}` sites (#{count}x)."
               when "fp_alias"
                 "Refine escape/region-isolation tracking to avoid conservative aliasing in `#{rule}` (#{count}x)."
               when "fp_other"
                 "Review recurring `#{rule}` false positives (`fp_other`, #{count}x)."
               else
                 "Review `#{rule}` (`#{verd}`, #{count}x)."
               end
        improvements << hint
      end

      FeedbackStats.new(
        total_entries: @entries_by_fp.size,
        by_verdict: by_verdict,
        by_rule: by_rule,
        tp_count: tp_count,
        fp_count: fp_count,
        observed_precision_pct: precision,
        top_fp_buckets: top_buckets,
        learned_tool_improvements: improvements,
      )
    end
  end
end
