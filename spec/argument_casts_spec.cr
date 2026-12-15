require "spec"
require "compiler/crystal/syntax"
require "../src/generator/prism_translator"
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

  it "uses the constructor class's own initialize signature" do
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
    B.new("x")
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "A.new(1.as(String))"
    source.should contain %(B.new("x".as(Int32)))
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
  it "uses the enclosing class signature for self calls even if the global name is ambiguous" do
    ast = Crystal::Parser.parse(<<-CR)
    class A
      def alignment=(value : Symbol)
      end
      def apply(value)
        self.alignment = value
      end
    end
    class B
      def alignment=(value : Int32)
      end
    end
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "self.alignment = value.as(Symbol)"
  end

  it "does not apply a class operator signature to a core literal comparison" do
    ast = Crystal::Parser.parse(<<-CR)
    class Table
      def ==(other : Table)
        true
      end
    end
    1 == 2
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "1 == 2"
    source.should_not contain ".as(Table)"
  end

  it "sets the element type on an array literal instead of casting it" do
    ast = Crystal::Parser.parse(<<-CR)
    def take(xs : Array(Int32 | String))
    end
    take([1])
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "[1] of Int32 | String"
    source.should_not contain "take([1].as"
  end

  it "routes non-literal array arguments through the runtime coercion helper" do
    ast = Crystal::Parser.parse(<<-CR)
    def take(xs : Array(Int32 | String))
    end
    take(values.fetch(:items))
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "Railcar.__to_array"
  end

  it "skips an alias signature for a receiver that is not self" do
    ast = Crystal::Parser.parse(<<-CR)
    class Row
      def add(item : String)
      end
      def <<(*args)
        add(*args)
      end
    end
    cells << 1
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "cells << 1"
    source.should_not contain "cells << 1.as(String)"
  end
  it "routes non-empty hash literals through the runtime hash coercion helper" do
    ast = Crystal::Parser.parse(<<-CR)
    def take(options : Hash(Symbol, String | Int32))
    end
    take({:name => "Ada"})
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "Railcar.__to_hash"
    source.should contain "Symbol, String | Int32"
  end

  it "annotates an empty hash literal with the expected key and value types" do
    ast = Crystal::Parser.parse(<<-CR)
    def take(options : Hash(Symbol, String | Int32))
    end
    take({} of Symbol => Railcar::Any)
    CR
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "of Symbol =>"
    source.should contain "String | Int32"
    source.should_not contain "__to_hash"
  end
end
