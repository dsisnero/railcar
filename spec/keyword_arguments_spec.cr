require "spec"
require "compiler/crystal/syntax"
require "../src/filters/keyword_arguments"
require "../src/generator/prism_translator"

# Translates Ruby, then folds keyword arguments the way Ruby passes them.
def keywords(ruby : String) : String
  ast = Railcar::PrismTranslator.translate(ruby).transform(Railcar::KeywordArguments.new)
  ast.to_s
end

describe Railcar::KeywordArguments do
  it "keeps named arguments for a method declared with keywords" do
    source = keywords("def k(x:)\n  x\nend\nk(x: 9)\n")
    source.should contain "k(x: 9)"
  end

  # Crystal makes the parameters after a splat named, whether the splat is the
  # anonymous separator or a real `*rest`. Detection used to look at whether the
  # splat had a name, which silently folded keyword arguments for
  # `def k(*rest, x:)` -- a translation that compiles and then fails at runtime.
  it "keeps named arguments when a named rest parameter precedes them" do
    source = keywords("def k(*rest, x:)\n  x\nend\nk(1, 2, x: 9)\n")
    source.should contain "def k(*__railcar_rest__, x)"
    source.should contain "k(1, 2, x: 9)"
  end

  # A multi-statement body is a nested Expressions; scanning used to reset there
  # and forget every keyword definition in the file.
  it "keeps keywords after a method with a multi-statement body" do
    source = keywords("def k(x:)\n  y = x\n  y\nend\nk(x: 9)\n")
    source.should contain "k(x: 9)"
  end

  it "keeps keywords for a double-splat method" do
    source = keywords("def k(**opts)\n  opts\nend\nk(a: 1, b: 2)\n")
    source.should contain "k(a: 1, b: 2)"
  end

  it "folds named arguments for a method that takes an options hash" do
    source = keywords("def k(opts)\n  opts\nend\nk(x: 9)\n")
    source.should contain "{:x => 9}"
  end

  it "accepts pre-scanned keyword definitions from sibling files" do
    known = Set(String).new
    known << "initialize"
    ast = Railcar::PrismTranslator.translate("Separator.new(1, border_type: :top)\n")
    source = ast.transform(Railcar::KeywordArguments.new(known, true)).to_s
    source.should contain "Separator.new(1, border_type: :top)"
  end
end
