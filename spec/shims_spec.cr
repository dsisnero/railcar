require "spec"
require "compiler/crystal/syntax"
require "../src/generator/shims"
require "../src/generator/prism_translator"

describe Railcar::Shims do
  it "injects the shared container coercion helpers once" do
    ast = Crystal::Parser.parse(<<-CR)
    Railcar.__to_array(values, Int32)
    Railcar.__to_hash(options, Symbol, String)
    CR
    source = Railcar::Shims.inject("values\n", ast)
    source.should contain "def self.__to_array"
    source.should contain "def self.__to_hash"
    source.scan(/def self\.__coerce/).size.should eq 1
  end
  it "builds a symbol lookup from the program's symbol literals" do
    ruby = <<-RUBY
    name = "left"
    name.to_sym
    {:left => 1, :right => 2}
    RUBY
    ast = Railcar::PrismTranslator.translate(ruby)
    source = Railcar::Shims.inject("generated\n", ast)
    source.should contain "def self.__to_sym(value : String) : Symbol"
    source.should contain %(when "left" then :left)
    source.should contain %(when "right" then :right)
  end
end
