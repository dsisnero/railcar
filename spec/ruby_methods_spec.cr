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

  it "ignores an escaped %% before a literal p" do
    result = ruby_methods(%(format("%%p")))
    result.should contain "%%p"
  end
end
