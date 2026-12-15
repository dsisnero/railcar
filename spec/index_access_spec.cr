require "spec"
require "compiler/crystal/syntax"
require "../src/filters/index_access"
require "../src/filters/proc_literals"
require "../src/generator/prism_translator"

def index_access(ruby : String) : String
  Railcar::Notes.reset
  ast = Railcar::PrismTranslator.translate(ruby).transform(Railcar::ProcLiterals.new)
  ast.transform(Railcar::IndexAccess.new).to_s
end

describe Railcar::IndexAccess do
  it "keeps [] on a Proc variable" do
    source = index_access("double = lambda { |x| x * 2 }\ndouble[7]")
    source.should contain "double[7]"
    source.should_not contain "double[7]?"
  end

  it "still makes Array indexing nil-returning" do
    source = index_access("values = [1, 2]\nvalues[0]")
    source.should contain "values[0]?"
  end
  it "adds a forwarding []? to a class that defines []" do
    source = index_access(<<-RUBY)
    class Box
      def [](key)
        @data[key]
      end
    end
    RUBY
    source.should contain "def []?(*args)"
    source.should contain "(self)[*args]"
  end
end
