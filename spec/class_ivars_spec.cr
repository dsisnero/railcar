require "spec"
require "compiler/crystal/syntax"
require "../src/filters/class_ivars"
require "../src/generator/prism_translator"

def class_ivars(ruby : String) : String
  Railcar::Notes.reset
  Railcar::PrismTranslator.translate(ruby).transform(Railcar::ClassIvars.new).to_s
end

describe Railcar::ClassIvars do
  it "turns a module-level instance variable into a class variable" do
    source = class_ivars(<<-RUBY)
    module Options
      @options = {}

      def self.define(name)
        @options[name] = true
      end
    end
    RUBY
    source.should contain "@@options = {"
    source.should contain "@@options[name] = true"
    source.should_not match(/(?<!@)@options/)
  end

  it "leaves instance variables in instance methods alone" do
    source = class_ivars(<<-RUBY)
    class Counter
      def initialize
        @count = 0
      end

      def increment
        @count += 1
      end
    end
    RUBY
    source.should contain "@count = 0"
    source.should contain "@count += 1"
    source.should_not contain "@@count"
  end

  it "rewrites singleton method references but not sibling instance methods" do
    source = class_ivars(<<-RUBY)
    class Registry
      @items = []

      def self.add(item)
        @items << item
      end

      def local
        @items = []
        @items
      end
    end
    RUBY
    source.should contain "@@items << item"
    source.should contain "@items = []"
  end

  it "marks a class whose class state moved to a class variable" do
    Railcar::Notes.reset
    ast = Railcar::PrismTranslator.translate(<<-RUBY)
    class Registry
      @items = []

      def self.items
        @items
      end
    end
    RUBY
    ast.transform(Railcar::ClassIvars.new)
    Railcar::Notes.all.map(&.node_type).should contain "ClassIvar"
  end

  it "leaves an instance-variable type declaration alone" do
    ast = Crystal::Parser.parse("class A\n  @root : String\n  def initialize\n    @root = \"\"\n  end\nend")
    source = ast.transform(Railcar::ClassIvars.new).to_s
    source.should contain "@root : String"
    source.should_not contain "@@root"
  end

  it "does not mark a module, where class variables have no subclassing difference" do
    Railcar::Notes.reset
    ast = Railcar::PrismTranslator.translate(<<-RUBY)
    module Options
      @options = {}

      def self.defined
        @options
      end
    end
    RUBY
    ast.transform(Railcar::ClassIvars.new)
    Railcar::Notes.all.map(&.node_type).should_not contain "ClassIvar"
  end
end

describe Railcar::ClassIvars do
  it "leaves a delegate macro's instance-variable target alone" do
    ast = Crystal::Parser.parse("class Style\n  @x = 1\n  def self.x; @x; end\n  delegate :vertical, to: @border\nend")
    source = ast.transform(Railcar::ClassIvars.new).to_s
    source.should contain "@@x"
    source.should contain "to: @border"
    source.should_not contain "to: @@border"
  end
end
