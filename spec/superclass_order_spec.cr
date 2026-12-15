require "spec"
require "compiler/crystal/syntax"
require "../src/filters/superclass_order"
require "../src/generator/prism_translator"

describe Railcar::SuperclassOrder do
  it "forward-declares a superclass defined later in the file" do
    ast = Railcar::PrismTranslator.translate(<<-RUBY)
    class DateTime < Date
      def to_liquid
        self
      end
    end

    class Date
      def to_liquid
        self
      end
    end
    RUBY
    source = ast.transform(Railcar::SuperclassOrder.new).to_s
    first = source.index("class DateTime < Date").not_nil!
    stub = source.index("class Date\nend").not_nil!
    stub.should be < first
  end

  it "leaves a superclass declared earlier untouched" do
    ast = Railcar::PrismTranslator.translate(<<-RUBY)
    class Base
    end

    class Child < Base
    end
    RUBY
    source = ast.transform(Railcar::SuperclassOrder.new).to_s
    source.scan(/class Base/).size.should eq 1
  end
end
