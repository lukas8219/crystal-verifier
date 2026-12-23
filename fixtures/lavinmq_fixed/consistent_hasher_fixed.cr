# Isolated fixed variant of RingConsistentHasher#get wrap-around lookup
# (lives strictly inside crystal-verifier/fixtures/ — never applied to LavinMQ).
class RingConsistentHasherFixed(T)
  def initialize
    @ring = Hash(UInt32, T).new
    @sorted_keys = Array(UInt32).new
  end

  def add(key : UInt32, value : T)
    @ring[key] = value
    idx = @sorted_keys.bsearch_index { |k| k >= key }
    if idx.nil?
      @sorted_keys << key
    elsif @sorted_keys[idx] != key
      @sorted_keys.insert(idx, key)
    end
  end

  # Fixed wrap-around: uses `@ring[@sorted_keys.first]` instead of `@ring.first.last`.
  def get(hash : UInt32) : T?
    return nil if @sorted_keys.empty?
    key = @sorted_keys.bsearch { |k| k >= hash }
    key ? @ring[key] : @ring[@sorted_keys.first]
  end
end
