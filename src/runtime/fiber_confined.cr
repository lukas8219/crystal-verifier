module CrystalVerifier
  # Raised when an object including `CrystalVerifier::FiberConfined` is accessed
  # from a fiber other than the first fiber that observed it under
  # `-Dverify_confinement`.
  class ConfinementError < Exception
  end

  # Zero-dependency runtime witness for fiber-confined classes.
  #
  # Compiled with `-Dverify_confinement`, records the first fiber's `object_id`
  # using lock-free acquire/CAS semantics and raises `ConfinementError` if any
  # other fiber invokes `assert_confined!`.
  #
  # Without `-Dverify_confinement`, `assert_confined!` compiles to an empty
  # no-op with zero runtime or memory overhead.
  module FiberConfined
    {% if flag?(:verify_confinement) %}
      @_cv_owner_fiber = Atomic(UInt64).new(0_u64)

      def assert_confined!(context : String = "") : Nil
        cur = Fiber.current.object_id
        owner = @_cv_owner_fiber.get(:acquire)
        if owner == 0_u64
          _, swapped = @_cv_owner_fiber.compare_and_set(0_u64, cur)
          owner = swapped ? cur : @_cv_owner_fiber.get(:acquire)
        end
        if owner != cur
          label = context.empty? ? self.class.name : "#{self.class.name} (#{context})"
          raise ConfinementError.new(
            "Confinement breach on #{label}: owned by fiber #{owner}, accessed from fiber #{cur}"
          )
        end
      end
    {% else %}
      def assert_confined!(context : String = "") : Nil
      end
    {% end %}
  end
end
