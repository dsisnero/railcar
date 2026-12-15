require "spec"
require "compiler/crystal/syntax"
require "../src/filters/parameter_types"
require "../src/generator/prism_translator"

def parameter_types(ruby : String) : String
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::ParameterTypes.new).to_s
end

describe Railcar::ParameterTypes do
  it "annotates an initializer parameter from X.new call sites" do
    source = parameter_types(<<-RUBY)
    class Money
      def initialize(cents)
        @cents = cents
      end
    end
    Money.new(150)
    RUBY
    source.should contain "def initialize(cents : Int32)"
  end

  it "unions the types seen at call sites and keeps defaults valid" do
    source = parameter_types(<<-RUBY)
    class Box
      def initialize(value = nil)
        @value = value
      end
    end
    Box.new(1)
    Box.new("two")
    RUBY
    source.should contain "def initialize(value : (Int32 | String) | Nil = nil)"
  end

  it "qualifies initializers by class" do
    source = parameter_types(<<-RUBY)
    class A
      def initialize(x)
        @x = x
      end
    end
    class B
      def initialize(x)
        @x = x
      end
    end
    A.new(1)
    B.new("two")
    RUBY
    source.should contain "class A\n  def initialize(x : Int32)"
    source.should contain "class B\n  def initialize(x : String)"
  end

  it "uses inferable call sites even when another argument's type is unknown" do
    source = parameter_types(<<-RUBY)
    class Box
      def initialize(value)
        @value = value
      end
      def copy(other)
        Box.new(other.value)
      end
    end
    Box.new(1)
    RUBY
    source.should contain "def initialize(value : Int32)"
  end

  it "leaves a parameter alone when no call argument has an inferable type" do
    source = parameter_types(<<-RUBY)
    class Box
      def initialize(value)
        @value = value
      end
    end
    x = something
    Box.new(x)
    RUBY
    source.should contain "def initialize(value)"
    source.should_not contain "value :"
  end

  it "does not annotate an already restricted parameter" do
    ast = Crystal::Parser.parse(<<-CR)
    class Box
      def initialize(value : String)
        @value = value
      end
    end
    Box.new(1)
    CR
    source = ast.transform(Railcar::ParameterTypes.new).to_s
    source.should contain "def initialize(value : String)"
  end
end
