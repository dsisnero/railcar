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
    out = translate_with_marks("case x\nwhen 1 then puts 1\nend\n")
    out.should_not be_empty
    out.should contain("TODO(railcar")
  end

  it "marks an unsupported construct with a stable code and its source location" do
    out = translate_with_marks("case x\nwhen 1 then puts 1\nend\n")
    out.should contain("T025 CaseNode")
    out.should contain("sample.rb:1:1")
  end

  it "explains what was emitted instead, not just what failed" do
    out = translate_with_marks("case x\nwhen 1 then puts 1\nend\n")
    out.should contain("branches were emitted as sequential expressions")
  end

  it "places the marker inline, above the code it describes" do
    out = translate_with_marks("x = 1\nunless x > 5\n  puts 1\nend\n")
    lines = out.lines
    idx = lines.index { |l| l.includes?("TODO(railcar T146 UnlessNode)") }
    idx.should_not be_nil
    # The marker must precede the condition it degraded, not trail the file.
    lines[(idx.not_nil! + 1)..].join.should contain("x > 5")
  end

  it "summarises every distinct marker once in the file header" do
    out = translate_with_marks("case a\nwhen 1 then 1\nend\ncase b\nwhen 2 then 2\nend\n")
    out.lines.first.should contain("railcar:")
    header_end = out.index("#\n").not_nil!
    header = out.byte_slice(0, header_end)
    header.scan(/\[T\d{3} \w+\]/).size.should eq 2 # CaseNode + WhenNode
    header.should contain("[T025 CaseNode] x2")
  end

  it "keeps the emitted Crystal compilable" do
    out = translate_with_marks("case x\nwhen 1 then puts 1\nelse puts 2\nend\n")
    # Comments must not swallow following code: strip them and the remainder
    # must still parse.
    # String#lines chomps by default (Crystal, unlike Ruby); chomp: false keeps
    # the separators so the rejoined source is byte-identical.
    code = out.lines(chomp: false).reject { |l| l.lstrip.starts_with?("#") }.join
    Crystal::Parser.parse(code).should_not be_nil
  end

  it "reset clears both the note list and the per-node tags" do
    translate_with_marks("case x\nwhen 1 then 1\nend\n")
    Railcar::Notes.all.should_not be_empty
    Railcar::Notes.reset
    Railcar::Notes.all.should be_empty
    Railcar::Notes.empty?.should be_true
  end
end
