require "spec"
require "../src/semantic"
require "../src/generator/type_inference"

# Crystal's semantic phase is the inferencer of last resort: emit with
# placeholders, ask the compiler what the types really are, feed them back.
describe "semantic type inference" do
  it "reads instance variable types out of the program registry" do
    source = <<-CR
      class Basket
        def initialize
          @count = 0
          @name = "items"
        end
      end

      Basket.new
      CR

    result = Railcar::TypeInference.run(source)
    result.ok?.should be_true
    vars = result.types["Basket"]?
    vars.should_not be_nil
    vars.not_nil!["@count"].should eq "Int32"
    vars.not_nil!["@name"].should eq "String"
  end

  it "reports semantic failure instead of guessing" do
    result = Railcar::TypeInference.run("def broken(\n")
    result.ok?.should be_false
    result.error.should_not be_nil
  end

  it "does not narrow a declared type from later writes" do
    # Documents the constraint that shapes the two-pass design: a placeholder
    # annotation survives, so refinement must come from the types flowing into
    # the container, not from re-reading the container afterwards.
    source = <<-CR
      class Basket
        def initialize
          @items = [] of Int32 | Nil
        end

        def add
          @items << 1
        end
      end

      Basket.new.add
      CR

    result = Railcar::TypeInference.run(source)
    result.types["Basket"]?.not_nil!["@items"].should eq "Array(Int32 | Nil)"
  end

  it "ignores classes the source does not define" do
    result = Railcar::TypeInference.run("class Own\n  def initialize\n    @x = 1\n  end\nend\nOwn.new\n")
    result.types.keys.should eq ["Own"]
  end
end
