require "spec"
require "compiler/crystal/syntax"
require "../src/filters/ivar_assignment_casts"

describe Railcar::IvarAssignmentCasts do
  it "casts a call assignment to an annotated ivar type" do
    ast = Crystal::Parser.parse(<<-CR)
    class Cell
      @table : Table
      def initialize(options)
        @table = options.fetch(:table)
      end
    end
    CR
    source = ast.transform(Railcar::IvarAssignmentCasts.new).to_s
    source.should contain "options.fetch(:table)).as(Table)"
  end

  it "leaves literal assignments alone" do
    ast = Crystal::Parser.parse(<<-CR)
    class Cell
      @colspan : Int32
      def initialize
        @colspan = 1
      end
    end
    CR
    source = ast.transform(Railcar::IvarAssignmentCasts.new).to_s
    source.should contain "@colspan = 1"
    source.should_not contain ".as(Int32)"
  end
end
