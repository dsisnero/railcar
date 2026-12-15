require "spec"
require "compiler/crystal/syntax"
require "../src/filters/argument_casts"

describe Railcar::ArgumentCasts do
  it "does not cast an argument already covered by the parameter type" do
    ast = Crystal::Parser.parse(<<-CR)
    def greet(name : String)
      name
    end
    greet("hi")
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should_not contain ".as(String)"
  end

  it "does not cast constructor calls when initialize signatures conflict" do
    ast = Crystal::Parser.parse(<<-CR)
    class A
      def initialize(x : String)
        @x = x
      end
    end
    class B
      def initialize(x : Int32)
        @x = x
      end
    end
    A.new(1)
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should_not contain ".as(String)"
  end

  it "still casts an argument whose inferred type is not covered" do
    ast = Crystal::Parser.parse(<<-CR)
    def greet(name : String)
      name
    end
    greet(1)
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "1.as(String)"
  end
end
