require "spec"
require "compiler/crystal/syntax"
require "../src/filters/block_params"
require "../src/generator/prism_translator"

def block_params(ruby : String) : String
  Railcar::Notes.reset
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::BlockParams.new).to_s
end

describe Railcar::BlockParams do
  it "captures a called block with a Proc type from call sites" do
    source = block_params(<<-RUBY)
    def take_block(&blk)
      blk.call(3)
    end
    puts take_block { |n| n * n }
    RUBY
    source.should contain "def take_block(&blk : Int32 -> Railcar::Any)"
    source.should contain "blk.call(3)"
  end

  it "infers the block parameter type from its call in the body" do
    source = block_params(<<-RUBY)
    def take_block(&blk)
      blk.call("hi")
    end
    puts take_block { |s| s }
    RUBY
    source.should contain "&blk : String -> Railcar::Any"
  end

  it "keeps a truthiness-only block as block_given?" do
    source = block_params(<<-RUBY)
    def maybe(&blk)
      blk ? 1 : 2
    end
    RUBY
    source.should contain "block_given?"
    source.should_not contain "&blk"
  end

  it "forwards a proc passed with &" do
    source = block_params(<<-RUBY)
    def call_it(&blk)
      blk.call
    end
    fn = lambda { 1 }
    call_it(&fn)
    RUBY
    source.should contain "call_it(&fn)"
  end
end
