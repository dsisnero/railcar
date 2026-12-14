require "spec"
require "compiler/crystal/syntax"
require "../src/filters/string_append"
require "../src/generator/prism_translator"

def string_append(ruby : String) : String
  Railcar::Notes.reset
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::StringAppend.new).to_s
end

describe Railcar::StringAppend do
  it "appends to a local accumulator" do
    source = string_append(<<-RUBY)
    out = ""
    out << "a"
    RUBY
    source.should contain %(out = out + "a")
  end

  it "appends inside the block that does the accumulating" do
    source = string_append(<<-RUBY)
    out = ""
    items.each { |item| out << item }
    RUBY
    source.should contain "out = out + item"
  end

  it "flattens a chain of appends into one assignment" do
    source = string_append(<<-RUBY)
    out = ""
    out << "a" << "b"
    RUBY
    source.should contain %(out = (out + "a") + "b")
  end

  it "appends to an instance variable assigned a string elsewhere" do
    source = string_append(<<-RUBY)
    class Builder
      def initialize
        @out = ""
      end

      def add(text)
        @out << text
      end
    end
    RUBY
    source.should contain "@out = @out + text"
  end

  it "appends to a string parameter" do
    ast = Crystal::Parser.parse("def add(buffer : String, text)\n  buffer << text\nend")
    ast.transform(Railcar::StringAppend.new).to_s.should contain "buffer = buffer + text"
  end

  it "appends to a computed string without assigning it" do
    source = string_append(<<-RUBY)
    pad = " " * 3 << "x"
    RUBY
    source.should contain %(pad = (" " * 3) + "x")
  end

  it "leaves array appends alone" do
    source = string_append(<<-RUBY)
    rows = []
    rows << 1
    RUBY
    source.should contain "rows << 1"
    source.should_not contain "rows = rows + 1"
  end

  it "leaves instance-variable array appends alone" do
    source = string_append(<<-RUBY)
    class Table
      def initialize
        @rows = []
      end

      def add(row)
        @rows << row
      end
    end
    RUBY
    source.should contain "@rows << row"
  end

  it "leaves an append on an unknown receiver alone" do
    source = string_append(<<-RUBY)
    h[:result] << "x"
    RUBY
    source.should contain "<<"
  end

  # A variable that one arm makes an Int and another a String is not a String
  # afterwards, and rewriting it would silently turn an append into addition.
  it "does not track a variable whose branches disagree" do
    source = string_append(<<-RUBY)
    value = ""
    if flag
      value = 1
    end
    value << "a"
    RUBY
    source.should contain %(value << "a")
  end

  it "marks the aliasing divergence" do
    Railcar::Notes.reset
    Railcar::PrismTranslator.translate(%(out = ""\nout << "a"\n))
      .transform(Railcar::StringAppend.new)
    Railcar::Notes.all.map(&.node_type).should contain "StringAppend"
  end
end
