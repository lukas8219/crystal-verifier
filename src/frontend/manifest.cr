require "json"

module CrystalVerifier::Frontend
  # External target manifest (TOML or JSON) allowing verification of repositories
  # like LavinMQ without modifying their source files.
  class Manifest
    include JSON::Serializable

    property name : String
    property entrypoint : String
    property targets : Array(String)
    property shared_roots : Array(String)
    property baseline : String?
    property vc_baseline : String?
    property drift_lock : String?
    property guarded_by : Hash(String, String)
    property immutables : Array(String)
    property invariants : Hash(String, Array(String))
    property slices : Hash(String, Array(String))
    property confined : Hash(String, Array(String)) = {} of String => Array(String)
    property boundary_external_types : Array(String) = [] of String
    property boundary_external_methods : Array(String) = [] of String
    property contracts : Hash(String, Array(String)) = {} of String => Array(String)
    property flags : Array(String) = [] of String
    property audit_all_classes : Bool

    def initialize(
      @name : String = "default",
      @entrypoint : String = "",
      @targets : Array(String) = [] of String,
      @shared_roots : Array(String) = [] of String,
      @baseline : String? = nil,
      @vc_baseline : String? = nil,
      @drift_lock : String? = nil,
      @guarded_by : Hash(String, String) = {} of String => String,
      @immutables : Array(String) = [] of String,
      @invariants : Hash(String, Array(String)) = {} of String => Array(String),
      @slices : Hash(String, Array(String)) = {} of String => Array(String),
      @confined : Hash(String, Array(String)) = {} of String => Array(String),
      @boundary_external_types : Array(String) = [] of String,
      @boundary_external_methods : Array(String) = [] of String,
      @contracts : Hash(String, Array(String)) = {} of String => Array(String),
      @flags : Array(String) = [] of String,
      @audit_all_classes : Bool = false,
    )
    end

    def for_slice(slice_name : String) : Manifest
      slice_targets = @slices[slice_name]? || raise KeyError.new("Unknown slice '#{slice_name}' in manifest '#{@name}'")
      Manifest.new(
        name: "#{@name}:#{slice_name}",
        entrypoint: @entrypoint,
        targets: slice_targets.dup,
        shared_roots: @shared_roots.dup,
        baseline: @baseline,
        vc_baseline: @vc_baseline,
        drift_lock: @drift_lock,
        guarded_by: @guarded_by.dup,
        immutables: @immutables.dup,
        invariants: @invariants.dup,
        slices: {} of String => Array(String),
        confined: @confined.dup,
        boundary_external_types: @boundary_external_types.dup,
        boundary_external_methods: @boundary_external_methods.dup,
        contracts: @contracts.dup,
        flags: @flags.dup,
        audit_all_classes: false,
      )
    end

    def self.load(path : String) : Manifest
      content = File.read(path)
      if path.ends_with?(".json")
        Manifest.from_json(content)
      else
        parse_toml(content)
      end
    end

    # Minimal TOML parser supporting sections, string arrays, booleans, and quoted strings.
    def self.parse_toml(content : String) : Manifest
      manifest = Manifest.new
      section = ""
      content.each_line do |raw_line|
        line = strip_comment(raw_line).strip
        next if line.empty?

        if line.starts_with?('[') && line.ends_with?(']')
          section = line[1...-1].strip
          next
        end

        eq_idx = line.index('=')
        next unless eq_idx
        key = line[0...eq_idx].strip.strip('"')
        val = line[(eq_idx + 1)..].strip

        case section
        when ""
          case key
          when "name"              then manifest.name = unquote(val)
          when "entrypoint"        then manifest.entrypoint = unquote(val)
          when "targets"           then manifest.targets = parse_string_array(val)
          when "shared_roots"      then manifest.shared_roots = parse_string_array(val)
          when "baseline"          then manifest.baseline = unquote(val)
          when "vc_baseline"       then manifest.vc_baseline = unquote(val)
          when "drift_lock"        then manifest.drift_lock = unquote(val)
          when "immutables"        then manifest.immutables = parse_string_array(val)
          when "flags"             then manifest.flags = parse_string_array(val)
          when "audit_all_classes" then manifest.audit_all_classes = (val == "true")
          end
        when "guarded_by"
          manifest.guarded_by[key] = unquote(val)
        when "invariants"
          manifest.invariants[key] = parse_string_array(val)
        when "slices"
          manifest.slices[key] = parse_string_array(val)
        when "confined"
          manifest.confined[key] = parse_string_array(val)
        when "boundaries"
          case key
          when "external_types"   then manifest.boundary_external_types = parse_string_array(val)
          when "external_methods" then manifest.boundary_external_methods = parse_string_array(val)
          end
        when "contracts"
          manifest.contracts[key] = parse_string_array(val)
        end
      end
      manifest
    end

    def matches_target?(full_type_name : String, def_name : String? = nil) : Bool
      return true if @targets.empty? && @audit_all_classes
      return false if @targets.empty?
      base_type = full_type_name.includes?('(') ? full_type_name.split('(', 2).first : full_type_name
      qualified = def_name ? "#{base_type}##{def_name}" : base_type
      qualified_dot = def_name ? "#{base_type}.#{def_name}" : base_type
      full_qualified = def_name ? "#{full_type_name}##{def_name}" : full_type_name
      full_qualified_dot = def_name ? "#{full_type_name}.#{def_name}" : full_type_name
      @targets.any? do |pattern|
        if pattern.ends_with?('*')
          prefix = pattern[0...-1]
          full_type_name.starts_with?(prefix) ||
            base_type.starts_with?(prefix) ||
            qualified.starts_with?(prefix) ||
            qualified_dot.starts_with?(prefix)
        else
          full_type_name == pattern ||
            base_type == pattern ||
            qualified == pattern ||
            qualified_dot == pattern ||
            full_qualified == pattern ||
            full_qualified_dot == pattern ||
            qualified.starts_with?("#{pattern}#") ||
            qualified_dot.starts_with?("#{pattern}.") ||
            base_type.starts_with?("#{pattern}::")
        end
      end
    end

    private def self.strip_comment(line : String) : String
      in_quote = false
      escaped = false
      String.build do |io|
        line.each_char do |ch|
          if escaped
            io << ch
            escaped = false
          elsif ch == '\\' && in_quote
            io << ch
            escaped = true
          elsif ch == '"'
            in_quote = !in_quote
            io << ch
          elsif ch == '#' && !in_quote
            break
          else
            io << ch
          end
        end
      end
    end

    private def self.unquote(val : String) : String
      v = val.strip
      if v.size >= 2 && v.starts_with?('"') && v.ends_with?('"')
        v[1...-1].gsub("\\\"", "\"").gsub("\\\\", "\\")
      elsif v.size >= 2 && v.starts_with?('\'') && v.ends_with?('\'')
        v[1...-1]
      else
        v
      end
    end

    private def self.parse_string_array(val : String) : Array(String)
      v = val.strip
      return [] of String unless v.starts_with?('[') && v.ends_with?(']')
      inner = v[1...-1].strip
      return [] of String if inner.empty?
      items = [] of String
      current = String::Builder.new
      in_quote = false
      escaped = false
      inner.each_char do |ch|
        if escaped
          current << ch
          escaped = false
        elsif ch == '\\' && in_quote
          current << ch
          escaped = true
        elsif ch == '"'
          in_quote = !in_quote
          current << ch
        elsif ch == ',' && !in_quote
          token = current.to_s.strip
          items << unquote(token) unless token.empty?
          current = String::Builder.new
        else
          current << ch
        end
      end
      last = current.to_s.strip
      items << unquote(last) unless last.empty?
      items
    end
  end
end
