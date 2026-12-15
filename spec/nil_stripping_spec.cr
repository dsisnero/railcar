require "spec"
require "compiler/crystal/syntax"
require "../src/filters/nil_stripping"

describe Railcar::NilStripping do
  it "does not wrap nil checks or respond_to checks in not_nil!" do
    ast = Crystal::Parser.parse(<<-CR)
    class Box
      @value : String | Nil
      def check
        if @value.nil?
          false
        else
          @value.responds_to?(:size)
        end
      end
    end
    CR
    source = ast.transform(Railcar::NilStripping.new).to_s
    source.should contain "@value.nil?"
    source.should contain "@value.responds_to?(:size)"
    source.should_not contain "@value.not_nil!.nil?"
    source.should_not contain "@value.not_nil!.responds_to?"
  end

  it "wraps ordinary calls on an annotated nilable ivar" do
    ast = Crystal::Parser.parse(<<-CR)
    class Box
      @value : String | Nil
      def text
        @value.upcase
      end
    end
    CR
    source = ast.transform(Railcar::NilStripping.new).to_s
    source.should contain "@value.not_nil!.upcase"
  end

  it "applies an ancestor's nilable annotation to a subclass" do
    ast = Crystal::Parser.parse(<<-CR)
    class Base
      @data : String | Nil
    end
    class Child < Base
      def text
        @data.upcase
      end
    end
    CR
    source = ast.transform(Railcar::NilStripping.new).to_s
    source.should contain "@data.not_nil!.upcase"
  end

  it "terminates on a superclass whose short name matches the class" do
    ast = Crystal::Parser.parse(<<-CR)
    class StringScanner < ::StringScanner
      @data : String | Nil
      def text
        @data.upcase
      end
    end
    CR
    source = ast.transform(Railcar::NilStripping.new).to_s
    source.should contain "@data.not_nil!.upcase"
  end

  it "strips a nilable delegate target" do
    ast = Crystal::Parser.parse(<<-CR)
    class Box
      @target : Base | Nil
      delegate(:size, to: @target)
    end
    CR
    source = ast.transform(Railcar::NilStripping.new).to_s
    source.should contain "to: @target.not_nil!"
  end
end
