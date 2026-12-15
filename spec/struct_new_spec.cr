require "spec"
require "compiler/crystal/syntax"
require "../src/filters/struct_new"
require "../src/filters/argument_casts"
require "../src/generator/prism_translator"

def struct_new(ruby : String) : String
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::StructNew.new).to_s
end

describe Railcar::StructNew do
  it "turns an unmutated Struct.new into a record" do
    source = struct_new(<<-RUBY)
    Point = Struct.new(:x, :y) do
      def dist
        x * x + y * y
      end
    end
    RUBY
    source.should contain "record(Point(T0, T1), x : T0, y : T1)"
    source.should contain "def dist"
    source.should_not contain "class Point"
    source.should_not contain "def x="
  end

  it "uses a class when a Struct is mutated" do
    source = struct_new(<<-RUBY)
    Point = Struct.new(:x, :y)
    point = Point.new(1, 2)
    point.x = 10
    RUBY
    source.should contain "class Point(T0, T1)"
    source.should contain "def x="
    source.should contain "def initialize(x : T0, y : T1)"
  end

  it "turns Data.define into an immutable record with keyword init" do
    source = struct_new(<<-RUBY)
    Point = Data.define(:x, :y) do
      def dist
        x + y
      end
    end
    RUBY
    source.should contain "record(Point(T0, T1), x : T0, y : T1)"
    source.should contain "def initialize(*, x : T0, y : T1)"
    source.should contain "def deconstruct"
    source.should contain "def deconstruct_keys(keys)"
    source.should contain "def with(*, x : T0 = @x, y : T1 = @y)"
    source.should_not contain "def x="
  end

  it "supports keyword_init on Struct.new records" do
    source = struct_new("Pair = Struct.new(:left, :right, keyword_init: true)")
    source.should contain "record(Pair(T0, T1), left : T0, right : T1)"
    source.should contain "def initialize(*, left : T0, right : T1)"
  end

  it "does not insert casts to generic type variables at call sites" do
    ast = Railcar::PrismTranslator.translate("Point = Struct.new(:x)\nPoint.new(1)")
      .transform(Railcar::StructNew.new)
    source = ast.transform(Railcar::ArgumentCasts.new).to_s
    source.should contain "Point.new(1)"
    source.should_not contain "as(T0)"
  end
end
