require "json"

module CIR
  # Effect lattice driving Lean 4 monad lowering and concurrency audits.
  enum Effect
    Pure       # Total pure Lean 4 function
    MayRaise   # Except CrystalExn α
    LocalMut   # ExceptT CrystalExn (StateM σ) α
    SharedRead # Fractional permission q (RWLock / lease)
    SharedMut  # Exclusive permission 1 (Mutex / atomic)
    CanYield   # Fiber suspension point (breaks atomic functionalization)
    UnsafePtr  # Pointer / mmap lease contract
  end

  # Bitmask helper representing a join-semilattice element over CIR::Effect.
  struct EffectSet
    include JSON::Serializable

    property effects : Array(Effect)

    def initialize(@effects : Array(Effect) = [] of Effect)
      normalize!
    end

    def self.pure : EffectSet
      EffectSet.new([Effect::Pure])
    end

    def pure? : Bool
      @effects.empty? || @effects == [Effect::Pure]
    end

    def includes?(effect : Effect) : Bool
      @effects.includes?(effect)
    end

    def add(effect : Effect) : EffectSet
      if effect == Effect::Pure
        return @effects.empty? ? EffectSet.pure : self
      end
      next_effects = @effects.reject(&.pure?)
      next_effects << effect unless next_effects.includes?(effect)
      EffectSet.new(next_effects)
    end

    def join(other : EffectSet) : EffectSet
      merged = (@effects + other.effects).reject(&.pure?).uniq
      merged.empty? ? EffectSet.pure : EffectSet.new(merged)
    end

    def |(other : EffectSet) : EffectSet
      join(other)
    end

    def to_lean_monad(return_type : String) : String
      if pure?
        return_type
      elsif includes?(Effect::LocalMut) || includes?(Effect::SharedMut)
        "ExceptT CrystalExn (StateM σ) (#{return_type})"
      else
        "Except CrystalExn (#{return_type})"
      end
    end

    private def normalize! : Nil
      if @effects.size > 1
        @effects.reject!(&.pure?)
      end
      @effects.uniq!
      @effects.sort_by!(&.value)
    end
  end
end
