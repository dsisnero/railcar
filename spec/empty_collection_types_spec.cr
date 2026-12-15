require "spec"
require "compiler/crystal/syntax"
require "../src/filters/empty_collection_types"
require "../src/generator/prism_translator"
require "../src/filters/proc_literals"

def typed_collections(ruby : String) : String
  Railcar::Notes.reset
  Railcar::EmptyCollectionTypes.apply(Railcar::PrismTranslator.translate(ruby)).to_s
end

describe Railcar::EmptyCollectionTypes do
  it "fills an empty collection in an if condition" do
    result = typed_collections("if ctx == {}\n  puts 1\nend")
    result.should contain "{} of Symbol => Railcar::Any"
  end

  it "infers a Hash value type from indexed assignment" do
    result = typed_collections("h = {}\nh[:k] ||= 0")
    result.should contain "{} of Symbol => Int32"
  end

  it "infers an empty array inside a lambda body" do
    ast = Railcar::PrismTranslator.translate("f = lambda { rows = []; rows << 1 }")
      .transform(Railcar::ProcLiterals.new)
    source = Railcar::EmptyCollectionTypes.apply(ast).to_s
    source.should contain "[] of Int32"
  end

  it "infers a Hash key and value type from []= writes" do
    result = typed_collections("h = {}\nh[\"k\"] = \"v\"")
    result.should contain "String => String"
  end
  it "uses an annotated ivar type for an empty collection assignment" do
    ast = Crystal::Parser.parse(<<-CR)
    class Row
      @cells : Array(String)
      def initialize
        @cells = [] of Int32
      end
    end
    CR
    source = Railcar::EmptyCollectionTypes.apply(ast).to_s
    source.should contain "[] of String"
  end

  it "widens a non-empty array literal when subsequent appends add another type" do
    result = typed_collections(<<-RUBY)
    class A; end
    class B < A; end
    buffer = [B.new]
    buffer << A.new
    RUBY
    result.should contain "of A | B"
  end

  it "handles non-empty and empty branches of an assigned conditional" do
    result = typed_collections(<<-RUBY)
    class A; end
    class B < A; end
    buffer = true ? [B.new] : []
    buffer << A.new
    RUBY
    result.should contain "[] of A"
  end
end
