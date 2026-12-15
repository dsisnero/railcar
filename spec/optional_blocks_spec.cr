require "spec"
require "compiler/crystal/syntax"
require "../src/filters/optional_blocks"
require "../src/generator/prism_translator"

def optional_blocks(ruby : String) : String
  Railcar::Notes.reset
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::OptionalBlocks.new).to_s
end

describe Railcar::OptionalBlocks do
  it "splits a yielding method into block and no-block overloads" do
    source = optional_blocks(<<-RUBY)
    def with_block
      return "no block" unless block_given?
      yield 21
    end
    RUBY
    source.scan(/def with_block/).size.should eq 2
    source.should contain "def with_block(&__railcar_block : Int32 -> Railcar::Any)"
    source.should contain "__railcar_block.call(21)"
    source.should_not match(/^\s*yield/)
    source.should_not contain "block_given?"
  end

  it "uses call-site block hints for an untyped yield argument" do
    source = optional_blocks(<<-RUBY)
    def each_optional(value)
      yield value if block_given?
    end
    each_optional("x") { |s| s.upcase }
    RUBY
    source.should contain "&__railcar_block : String -> Railcar::Any"
  end

  it "leaves a method without block_given? alone" do
    source = optional_blocks(<<-RUBY)
    def always
      yield 1
    end
    RUBY
    source.should contain "yield 1"
    source.scan(/def always/).size.should eq 1
  end
end

describe Railcar::OptionalBlocks do
  it "splits a method that tests a captured block's presence into overloads" do
    ast = Crystal::Parser.parse(<<-CR)
    def maybe(&block : Int32 -> Int32)
      if block
        block.call(1)
      else
        :none
      end
    end
    CR
    source = ast.transform(Railcar::OptionalBlocks.new).to_s
    source.scan(/def maybe/).size.should eq 2
    source.should contain "def maybe(&block : Int32 -> Int32)"
    source.should contain ":none"
    source.split("def maybe").last.should_not contain "block"
  end
end
