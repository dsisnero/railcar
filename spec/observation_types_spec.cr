require "spec"
require "json"
require "../src/generator/observation_types"

describe Railcar::ObservationTypes do
  it "accepts a Crystal type from a static type source" do
    raw = JSON.parse(<<-JSON)
    {
      "Thing::Box": {
        "initialize": {
          "params": {
            "value": { "type": { "crystal": "Thing::Result | Nil" } }
          },
          "returns": { "type": { "crystal": "Array(String)" } }
        }
      }
    }
    JSON
    observations = Railcar::ObservationTypes.new(raw)
    observations["Thing::Box", "initialize"].should eq({"value" => "Thing::Result | Nil"})
    observations.returns["initialize"].should eq("Array(String)")
    observations.observed_classes.should contain "Thing::Result"
    observations.observed_classes.should_not contain "String"
  end
end
