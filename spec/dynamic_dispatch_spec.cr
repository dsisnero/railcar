require "spec"
require "compiler/crystal/syntax"
require "../src/filters/dynamic_dispatch"
require "../src/generator/prism_translator"

describe Railcar::DynamicDispatch do
  it "lowers a self send over known setters to a static case" do
    ast = Crystal::Parser.parse(<<-CR)
    class Box
      property(:width)
      def set(m, v)
        __send__ "\#{m}=", v
      end
    end
    CR
    source = ast.transform(Railcar::DynamicDispatch.new).to_s
    source.should contain "case"
    source.should contain %("width=")
    source.should contain "self.width = v"
  end

  it "lowers a public_send named by a literal hash lookup" do
    source = Railcar::PrismTranslator.translate(<<-RUBY).transform(Railcar::DynamicDispatch.new).to_s
    def pad(value, position, length)
      positions = { left: :ljust, right: :rjust, center: :center }
      value.public_send(positions[position], length)
    end
    RUBY
    source.should contain "case"
    source.should contain %("ljust")
    source.should contain "value.ljust(length)"
  end

  it "lowers const_get over classes in the namespace to a class-returning case" do
    ast = Crystal::Parser.parse(<<-CR)
    module Outer
      class A; end
      class B; end
      def self.lookup(name)
        Outer.const_get(name)
      end
    end
    CR
    source = ast.transform(Railcar::DynamicDispatch.new).to_s
    source.should contain "case"
    source.should contain %("A")
    source.should contain %("B")
  end

  it "leaves an unresolvable send marked for the unsupported stub pass" do
    Railcar::Notes.reset
    ast = Crystal::Parser.parse("def f(obj, name); obj.send(name); end")
    source = ast.transform(Railcar::DynamicDispatch.new).to_s
    source.should contain "obj.send(name)"
    Railcar::Notes.all.map(&.node_type).should contain "DynamicDispatch"
  end
  it "filters setter dispatch candidates by the interpolation suffix" do
    ast = Crystal::Parser.parse(<<-CR)
    class Box
      property(:width)
      def apply(options)
        options.each do |m, v|
          __send__ "\#{m}=", v
        end
      end
    end
    CR
    source = ast.transform(Railcar::DynamicDispatch.new).to_s
    source.should contain %(when "width=")
    source.should_not contain %(when "apply")
  end
end
