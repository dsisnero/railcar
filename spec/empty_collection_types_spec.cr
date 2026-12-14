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
end
