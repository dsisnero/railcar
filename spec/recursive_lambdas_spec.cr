require "spec"
require "compiler/crystal/syntax"
require "../src/filters/recursive_lambdas"
require "../src/generator/prism_translator"

def recursive_lambdas(ruby : String) : String
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::RecursiveLambdas.new).to_s
end

describe Railcar::RecursiveLambdas do
  it "makes a self-calling lambda recursive" do
    source = recursive_lambdas(<<-RUBY)
    resolve = lambda do |x|
      x > 0 ? resolve.call(x - 1) : 0
    end
    resolve.call(3)
    RUBY
    source.should contain "resolve = nil"
    source.should contain "resolve.not_nil!.call"
  end

  # Kramdown's only_phrasing_content sits inside an `&&` in a nested block.
  # The old hand-written reference walker did not know AndNode, so the lambda
  # was not recognised as recursive at all.
  it "finds the self-reference inside a boolean operator" do
    source = recursive_lambdas(<<-RUBY)
    only_phrasing_content = lambda do |c|
      c.children.all? do |cc|
        c.ok? && only_phrasing_content.call(cc)
      end
    end
    only_phrasing_content.call(el)
    RUBY
    source.should contain "only_phrasing_content = nil"
    source.should contain "only_phrasing_content.not_nil!.call(cc)"
  end

  it "makes references to an earlier recursive lambda nil-safe too" do
    source = recursive_lambdas(<<-RUBY)
    first = lambda { |c| c ? first.call(c) : nil }
    second = proc do |c|
      first.call(c) || second.call(c)
    end
    RUBY
    source.should contain "first = nil"
    source.should contain "second = nil"
    source.should contain "first.not_nil!.call(c)"
    source.should contain "second.not_nil!.call(c)"
  end
end
