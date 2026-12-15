require "spec"
require "compiler/crystal/syntax"
require "../src/filters/proc_literals"
require "../src/generator/prism_translator"

def proc_literals(ruby : String) : String
  Railcar::Notes.reset
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::ProcLiterals.new).to_s
end

describe Railcar::ProcLiterals do
  it "turns lambda into a typed ProcLiteral" do
    source = proc_literals("add = lambda { |a, b| a + b }")
    source.should contain "->(a : Int32, b : Int32)"
    source.should_not contain "lambda"
  end

  it "turns proc into a ProcLiteral" do
    source = proc_literals("square = proc { |x| x * x }")
    source.should contain "->(x : Int32)"
    source.should_not contain "proc"
  end

  it "types an existing arrow literal" do
    source = proc_literals("double = ->(x) { x * 2 }")
    source.should contain "->(x : Int32)"
  end

  it "keeps a restriction that is already present" do
    source = proc_literals("show = ->(x : String) { x.upcase }")
    source.should contain "->(x : String)"
  end

  it "renames ignored underscore parameters" do
    source = proc_literals("pick = ->(_, x) { x }")
    source.should contain "->(_unused_1 : Int32"
    source.should contain "x : Int32"
    source.should_not contain "(_ :"
  end

  it "infers a Proc parameter type from a uniquely defined method called on it" do
    source = proc_literals(<<-RUBY)
    class Box
      def secret
        1
      end
    end

    class Other
      def run
        fn = ->(box) { box.send(:secret) }
        fn
      end
    end
    RUBY
    source.should contain "box : ::Box"
  end

  it "marks a parameter with no usable hints" do
    Railcar::Notes.reset
    Railcar::PrismTranslator.translate("identity = lambda { |x| x }")
      .transform(Railcar::ProcLiterals.new)
    Railcar::Notes.all.map(&.node_type).should contain "ProcParameterType"
  end
end
