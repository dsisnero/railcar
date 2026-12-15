require "spec"
require "compiler/crystal/syntax"
require "../src/filters/ruby_methods"
require "../src/generator/prism_translator"

def ruby_methods(ruby : String) : String
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::RubyMethods.new).to_s
end

describe Railcar::RubyMethods do
  it "leaves a format string without placeholders as a plain string" do
    ruby_methods(%(format("plain"))).should eq %("plain")
  end

  it "formats a single placeholder-free format string" do
    result = ruby_methods(%(format("%%literal")))
    result.should contain "%"
    result.should_not contain "format("
  end

  it "rewrites %p to %s and inspects the argument" do
    result = ruby_methods(%(format("%p", :sym)))
    result.should contain ".inspect"
    result.should_not contain "%p"
  end

  it "uses half-away-from-zero rounding like Ruby" do
    ruby_methods("12.345.round(2)").should contain "mode: :ties_away"
  end

  it "passes the away-from-zero mode to zero-argument round" do
    ruby_methods("2.5.round").should contain ":ties_away"
  end

  it "maps Ruby's half: :even to ties-even" do
    result = ruby_methods("2.5.round(half: :even)")
    result.should contain ":ties_even"
    result.should_not contain "half:"
  end

  it "passes an explicit zero start to sum" do
    ruby_methods("values.sum").should contain "values.sum(0)"
  end

  it "leaves sum with a block alone" do
    result = ruby_methods("values.sum { |x| x }")
    result.should_not contain "sum(0)"
  end

  it "does not rewrite a user-defined sum method" do
    result = ruby_methods("def sum\n  1\nend\nvalue.sum")
    result.should_not contain "sum(0)"
  end

  it "ignores an escaped %% before a literal p" do
    result = ruby_methods(%(format("%%p")))
    result.should contain "%%p"
  end
end
