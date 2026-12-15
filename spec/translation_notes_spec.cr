require "spec"
require "../src/generator/prism_translator"
require "../src/generator/comment_emitter"
require "../src/generator/translation_notes"

# The transpiler must never refuse to translate. Anything it can't handle
# faithfully is emitted best-effort and marked, so the generated project still
# builds and the gap is visible at the exact line it affects.
# Translate a snippet and render it with markers.
def translate_with_marks(source : String) : String
  Railcar::Notes.reset
  ast = Railcar::PrismTranslator.translate(source, "sample.rb")
  Railcar::Comments.emit(ast)
end

describe "translation notes" do
  it "records nothing for fully supported code" do
    Railcar::Notes.reset
    Railcar::PrismTranslator.translate(%(puts "hello"\nx = 1 + 2\n), "sample.rb")
    Railcar::Notes.all.should be_empty
  end

  it "still emits output for a construct it cannot translate" do
    out = translate_with_marks("x = defined?(foo)\nputs x.inspect\n")
    out.should_not be_empty
    out.should contain("TODO(railcar")
  end

  it "marks an unsupported construct with a stable code and its source location" do
    out = translate_with_marks("x = defined?(foo)\nputs x.inspect\n")
    out.should contain("T046 DefinedNode")
    out.should contain("sample.rb:1:5")
  end

  it "explains what was emitted instead, not just what failed" do
    out = translate_with_marks("x = defined?(foo)\nputs x.inspect\n")
    out.should contain("runtime reflection primitive")
  end

  it "places the marker inline, above the code it describes" do
    out = translate_with_marks("x = 1\ny = defined?(x)\nputs y.inspect\n")
    lines = out.lines
    idx = lines.index { |l| l.includes?("TODO(railcar T046 DefinedNode)") }
    idx.should_not be_nil
    # The marker must precede the condition it degraded, not trail the file.
    lines[(idx.not_nil! + 1)..].join('\n').should contain("y =")
  end

  it "summarises every distinct marker once in the file header" do
    out = translate_with_marks("a = defined?(x)\nb = defined?(y)\n")
    out.lines.first.should contain("railcar:")
    header_end = out.index("#\n").not_nil!
    header = out.byte_slice(0, header_end)
    header.scan(/\[T\d{3} \w+\]/).size.should eq 1 # DefinedNode
    header.should contain("[T046 DefinedNode] x2")
  end

  it "keeps the emitted Crystal compilable" do
    out = translate_with_marks("x = defined?(foo)\nputs x.inspect\n")
    # Comments must not swallow following code: strip them and the remainder
    # must still parse.
    # String#lines chomps by default (Crystal, unlike Ruby); chomp: false keeps
    # the separators so the rejoined source is byte-identical.
    code = out.lines(chomp: false).reject { |l| l.lstrip.starts_with?("#") }.join
    Crystal::Parser.parse(code).should_not be_nil
  end

  it "classifies marker kinds for the machine-readable ledger" do
    Railcar::Notes.kind_for("DynamicSymbol").should eq "semantic_divergence"
    Railcar::Notes.kind_for("DynamicDispatch").should eq "compile_blocker"
    Railcar::Notes.kind_for("SomeFutureNote").should eq "approximation"
  end

  it "reset clears both the note list and the per-node tags" do
    translate_with_marks("x = defined?(foo)\n")
    Railcar::Notes.all.should_not be_empty
    Railcar::Notes.reset
    Railcar::Notes.all.should be_empty
    Railcar::Notes.empty?.should be_true
  end
end
