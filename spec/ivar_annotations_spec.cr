require "spec"
require "compiler/crystal/syntax"
require "../src/filters/ivar_annotations"
require "../src/generator/prism_translator"

describe Railcar::IvarAnnotations do
  it "matches annotations for a compact qualified module path" do
    ruby = <<-RUBY
    module Kramdown::Converter::SyntaxHighlighter
      module Rouge
        class Legacy
          def initialize
            @wrap = nil
          end
        end
      end
    end
    RUBY
    ast = Railcar::PrismTranslator.translate(ruby)
    annotations : Hash(String, Hash(String, String)) = {
      "Kramdown::Converter::SyntaxHighlighter::Rouge::Legacy" => {"@wrap" => "Railcar::Any"},
    }
    source = ast.transform(Railcar::IvarAnnotations.new(annotations)).to_s
    source.should contain "@wrap : Railcar::Any"
  end
end
