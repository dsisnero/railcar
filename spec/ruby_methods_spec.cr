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

  it "uses floor division for integer operands" do
    ruby_methods("7 / 2").should contain "7 // 2"
  end

  it "leaves float division as /" do
    source = ruby_methods("7 / 2.0")
    source.should contain "7 / 2.0"
    source.should_not contain "//"
  end

  it "routes unknown division operands through the runtime shim" do
    ruby_methods("value / 2").should contain "Railcar.__div(value, 2)"
  end

  it "converts zero-argument round on floats to an integer" do
    result = ruby_methods("3.14.round")
    result.should contain "round(:ties_away)"
    result.should contain ".to_i"
  end

  it "leaves round with digits as a float" do
    result = ruby_methods("3.14159.round(2)")
    result.should contain "round(2"
    result.should_not contain ".to_i"
  end

  it "converts ceil and floor on floats to integers" do
    ruby_methods("3.1.ceil").should contain ".ceil.to_i"
    ruby_methods("3.9.floor").should contain ".floor.to_i"
  end

  it "renames String#lines so line endings are preserved" do
    ruby_methods("text.lines").should contain ".__lines"
  end

  it "leaves a call with arguments on lines alone" do
    ruby_methods("text.lines(\"|\")").should contain ".lines("
    ruby_methods("text.lines(\"|\")").should_not contain "__lines"
  end

  it "lowers Ruby catch/throw to tagged exception helpers" do
    source = ruby_methods("result = catch(:done) do\n  throw :done, 42\nend")
    source.should contain "Railcar.__catch(:done)"
    source.should contain "Railcar.__throw(:done, 42)"
  end

  it "leaves user-defined catch/throw methods alone" do
    source = ruby_methods("def catch(x)\n  x\nend\ncatch(1)")
    source.should_not contain "__catch"
  end

  it "routes Array#zip through the nil-padding helper" do
    ruby_methods("a.zip(b)").should contain "Railcar.__zip(a, b)"
  end

  it "materializes partition and maps each_with_index eagerly" do
    ruby_methods("a.partition { |x| x }").should contain "to_a"
    ruby_methods("a.each_with_index.map { |x, i| x * i }").should contain "map_with_index"
  end

  it "routes puts on an array literal through the recursive helper" do
    ruby_methods("puts [1, 2] + [3]").should contain "Railcar.__puts"
  end

  it "routes no-capture regex scan through the String helper" do
    ruby_methods(%(s.scan(/w+/))).should contain "Railcar.__scan(s, /w+/)"
    ruby_methods(%(s.scan(/(a)/))).should contain "Railcar.__scan_captures(s, /(a)/)"
  end

  it "routes multi-character padding through the padding helpers" do
    ruby_methods(%("a".center(3, "ab"))).should contain "Railcar.__center(\"a\", 3, \"ab\")"
  end

  it "routes multi-argument starts_with?/end_with? through helpers" do
    ruby_methods(%(s.start_with?("a", "b"))).should contain "Railcar.__starts_with(s, [\"a\", \"b\"])"
    ruby_methods(%(s.end_with?("a", "b"))).should contain "Railcar.__ends_with(s, [\"a\", \"b\"])"
  end

  it "lowers Object.new and Kernel#Array conversions" do
    ruby_methods("Object.new").should contain "Railcar.__object_new"
    ruby_methods("Array(1)").should contain "[1]"
    ruby_methods("nil.to_i").should eq "0"
  end

  it "folds Symbol#to_proc.call and literal map(&:to_sym)" do
    ruby_methods(%(:upcase.to_proc.call("hi"))).should eq %("hi".upcase)
    ruby_methods(%([ "a", "b" ].map(&:to_sym))).should eq "[:a, :b]"
  end

  it "gives Hash.new(default) a concrete key and value type" do
    ruby_methods("Hash.new(0)").should contain "Hash(Railcar::Any, Int32).new(0)"
  end

  it "ignores an escaped %% before a literal p" do
    result = ruby_methods(%(format("%%p")))
    result.should contain "%%p"
  end
  it "lowers utf-8 encode with invalid: :replace to scrubbing" do
    result = ruby_methods(%(text.encode("utf-8", invalid: :replace)))
    result.should contain "text.scrub"
    result.should_not contain "encode"
  end

  it "does not rename lines when the program defines its own lines method" do
    result = ruby_methods("def lines\n  []\nend\ncell.lines")
    result.should contain "cell.lines"
    result.should_not contain "__lines"
  end

  it "lowers Integer with an explicit base" do
    ruby_methods(%(Integer(markup, 10))).should contain "markup.to_i(10)"
  end
end
