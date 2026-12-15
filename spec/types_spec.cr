require "spec"
require "compiler/crystal/syntax"
require "../src/filters/types"

describe Railcar::Types do
  it "joins known types and drops bottom branches" do
    result = Railcar::Types.combine([
      Railcar::Types::Outcome.known("String"),
      Railcar::Types::Outcome.bottom,
    ])
    result.known?.should be_true
    result.type.should eq "String"
  end

  it "keeps unknown when any alternative is unknown" do
    result = Railcar::Types.combine([
      Railcar::Types::Outcome.known("String"),
      Railcar::Types::Outcome.unknown,
    ])
    result.unknown?.should be_true
  end

  it "treats an if with an untyped else as nil-unioning" do
    ast = Crystal::Parser.parse("if ok\n  1\nend")
    result = Railcar::Types.analyze(ast)
    result.type.should eq "Int32 | Nil"
  end

  it "treats raise as bottom and filters it out of a union" do
    ast = Crystal::Parser.parse("if ok\n  raise \"bad\"\nelse\n  \"ok\"\nend")
    result = Railcar::Types.analyze(ast)
    result.known?.should be_true
    result.type.should eq "String"
  end

  it "preserves nested unions when joining top-level alternatives" do
    joined = Railcar::Types.union(["Hash(Symbol, Int32 | String)", "Symbol"])
    joined.should eq "Hash(Symbol, Int32 | String) | Symbol"
  end

  it "checks whether a declared type covers an inferred alternative" do
    Railcar::Types.covers?("Int32 | Nil", "Int32").should be_true
    Railcar::Types.covers?("Int32", "Int32 | Nil").should be_false
    Railcar::Types.covers?("Array(Int32 | String)", "Array(Int32 | String)").should be_true
  end

  it "bounds deep or huge carried types to unknown" do
    deep = "Array(" * 17 + "Int32" + ")" * 17
    Railcar::Types.bounded(deep).should be_nil
    Railcar::Types.bounded("Array(Int32)").should eq "Array(Int32)"
  end
end
