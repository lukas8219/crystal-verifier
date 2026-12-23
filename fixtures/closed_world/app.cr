annotation Verify
end

class BaseHandler
  def handle(x : Int32) : Int32
    x &+ 1
  end

  macro inherited
    @@subclasses = [] of String
    macro finished
      def self.registered_name : String
        {{ @type.name.stringify }}
      end
    end
  end
end

class BaseHandler
  def handle(x : Int32) : Int32
    previous_def(x) &+ 10
  end
end

struct ValBox(T)
  getter value : T

  def initialize(@value : T)
  end
end

@[Verify]
class ConcreteHandler < BaseHandler
  def compute(a : Int32, b : Int32 | Nil) : Int32
    box = ValBox(Int32).new(a)
    if b.is_a?(Int32)
      handle(box.value) &+ b
    else
      handle(box.value)
    end
  end
end

h = ConcreteHandler.new
h.compute(1, 2)
h.compute(1, nil)
ConcreteHandler.registered_name
