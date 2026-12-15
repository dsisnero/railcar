require "spec"
require "../src/generator/prism_translator"
require "../src/pipeline"

describe Railcar::Pipeline do
  it "has a sound dependency order" do
    Railcar::Pipeline.validate!
  end

  it "keeps the full expected pass chain in order" do
    Railcar::Pipeline::PASSES.map(&.name).should eq [
      "RequireRewriter",
      "IvarAnnotations",
      "StructNew",
      "KeywordArguments",
      "Forwardable",
      "ModuleFunctions",
      "ClassIvars",
      "TopLevelIncludes",
      "RecursiveLambdas",
      "ProcLiterals",
      "BlockParams",
      "OptionalBlocks",
      "MethodMissing",
      "RequireGuard",
      "ConstantHoist",
      "ReservedMethods",
      "ConditionalTypes",
      "HoistDefs",
      "RubyMethods",
      "EnumerableInclude",
      "SuperclassOrder",
      "DynamicDispatch",
      "ClassVarTypes",
      "IndexAccess",
      "AttributeReads",
      "ApplyObservations",
      "AttributeTypes",
      "ArgumentCasts",
      "ParameterTypes",
      "ParameterCasts",
      "StringAppend",
      "EmptyCollectionTypes",
      "DefaultValueCasts",
      "IvarAssignmentCasts",
      "NilStripping",
      "UnsupportedStubs",
      "ConditionalArguments",
    ]
  end

  it "declares ordering constraints that protect known interactions" do
    by_name = Railcar::Pipeline::PASSES.to_h { |pass| {pass.name, pass.requires} }
    by_name["KeywordArguments"].should eq ["StructNew"]
    by_name["Forwardable"].should eq ["KeywordArguments"]
    by_name["ProcLiterals"].should eq ["RecursiveLambdas"]
    by_name["DynamicDispatch"].should eq ["RubyMethods"]
    by_name["ClassVarTypes"].should eq ["DynamicDispatch"]
    by_name["EnumerableInclude"].should eq ["RubyMethods"]
    by_name["SuperclassOrder"].should eq ["RubyMethods"]
    by_name["ConstantHoist"].should eq ["RequireGuard"]
    by_name["StringAppend"].should eq ["AttributeReads", "ParameterTypes"]
    by_name["AttributeTypes"].should eq ["ApplyObservations"]
    by_name["ArgumentCasts"].should eq ["StructNew", "ApplyObservations", "AttributeTypes"]
    by_name["ParameterTypes"].should eq ["ArgumentCasts", "ApplyObservations", "AttributeTypes"]
    by_name["ParameterCasts"].should eq ["ParameterTypes"]
    by_name["EmptyCollectionTypes"].should eq ["ApplyObservations", "ParameterTypes"]
    by_name["DefaultValueCasts"].should eq ["EmptyCollectionTypes"]
    by_name["IvarAssignmentCasts"].should eq ["DefaultValueCasts"]
    by_name["NilStripping"].should eq ["IvarAssignmentCasts"]
  end

  it "keeps ConditionalArguments last" do
    Railcar::Pipeline::PASSES.last.name.should eq "ConditionalArguments"
  end
end
