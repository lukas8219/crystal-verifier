require "digest/sha256"
require "json"
require "../cir"

module CrystalVerifier::Frontend
  # Disk cache for serialized CIR::Module snapshots keyed by Crystal version,
  # compiler flags, manifest settings, shard.lock, and repo .cr source hashes.
  module CirCache
    CACHE_DIR = ".formal-cache"
    VERSION   = "cir-cache-v1"

    def self.compute_key(
      entrypoint : String,
      repo_dir : String,
      manifest_content : String = "",
      flags : Array(String) = [] of String,
    ) : String
      digest = Digest::SHA256.new
      digest.update("#{VERSION}\n")
      digest.update("crystal:#{Crystal::VERSION}\n")
      digest.update("entry:#{File.expand_path(entrypoint)}\n")
      digest.update("flags:#{flags.sort.join(",")}\n")
      digest.update("manifest:#{Digest::SHA256.hexdigest(manifest_content)}\n")

      shard_lock = File.join(repo_dir, "shard.lock")
      if File.exists?(shard_lock)
        digest.update("shard.lock:#{Digest::SHA256.hexdigest(File.read(shard_lock))}\n")
      end

      files = collect_source_files(entrypoint, repo_dir)
      files.sort.each do |path|
        begin
          content = File.read(path)
          digest.update("#{path}:#{Digest::SHA256.hexdigest(content)}\n")
        rescue
          # Ignore unreadable files during hashing
        end
      end
      digest.final.hexstring
    end

    def self.cache_path(repo_dir : String, key : String) : String
      File.join(repo_dir, CACHE_DIR, "#{key[0, 16]}.cir.json")
    end

    def self.load(repo_dir : String, key : String) : CIR::Module?
      path = cache_path(repo_dir, key)
      return nil unless File.exists?(path)
      CIR::Module.from_json(File.read(path))
    rescue
      nil
    end

    def self.save(repo_dir : String, key : String, mod : CIR::Module) : String
      dir = File.join(repo_dir, CACHE_DIR)
      Dir.mkdir_p(dir)
      path = cache_path(repo_dir, key)
      File.write(path, mod.to_json)
      path
    end

    def self.clear(repo_dir : String) : Nil
      dir = File.join(repo_dir, CACHE_DIR)
      return unless Dir.exists?(dir)
      Dir.glob(File.join(dir, "*.cir.json")).each { |f| File.delete?(f) }
    end

    private def self.collect_source_files(entrypoint : String, repo_dir : String) : Array(String)
      abs_ep = File.expand_path(entrypoint)
      src_dir = File.join(repo_dir, "src")
      if Dir.exists?(src_dir)
        files = Dir.glob(File.join(src_dir, "**", "*.cr"))
        files << abs_ep unless files.includes?(abs_ep)
        return files
      end
      [abs_ep]
    end
  end
end
