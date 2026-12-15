require "spec"
require "compiler/crystal/syntax"
require "../src/filters/enumerable_include"
require "../src/generator/prism_translator"

describe Railcar::EnumerableInclude do
  it "gives a bare Enumerable include the observed-union type" do
    Railcar::Notes.reset
    source = Railcar::EnumerableInclude.new.process(
      Railcar::PrismTranslator.translate("class Box\n  include Enumerable\nend")).to_s
    source.should contain "include Enumerable(Railcar::Any)"
    source.should contain "class Box"
    Railcar::Notes.all.map(&.node_type).should contain "EnumerableInclude"
  end

  it "defers the include into a reopening at the end of the file" do
    source = Railcar::EnumerableInclude.new.process(
      Railcar::PrismTranslator.translate("module Outer\n  class Box\n    include Enumerable\n  end\nend")).to_s
    source.index("include Enumerable(Railcar::Any)").not_nil!.should be > source.index("end").not_nil!
    source.should contain "class Outer::Box"
  end

  it "leaves a parameterized Enumerable alone" do
    ast = Crystal::Parser.parse("class Box\n  include Enumerable(Int32)\nend")
    source = Railcar::EnumerableInclude.new.process(ast).to_s
    source.should contain "include Enumerable(Int32)"
    source.should_not contain "Railcar::Any"
  end

  it "leaves other includes alone" do
    ast = Crystal::Parser.parse("class Box\n  include Comparable\nend")
    source = Railcar::EnumerableInclude.new.process(ast).to_s
    source.should contain "include Comparable"
  end
end
