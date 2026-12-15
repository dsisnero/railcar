require "./generator/app_generator"
require "./generator/rbs_generator"
require "./generator/source_parser"
require "./generator/prism_translator"
require "./generator/prelude"
require "./generator/shims"
require "./generator/type_inference"
require "json"
require "./generator/comment_emitter"
require "./pipeline"
require "compiler/crystal/formatter"

# Ensure Crystal stdlib is findable at runtime for semantic analysis.
# CRYSTAL_STDLIB is set as an env var during `make` and baked in via macro.
CRYSTAL_STDLIB_PATH = {{ env("CRYSTAL_STDLIB") || "" }}
unless CRYSTAL_STDLIB_PATH.empty?
  ENV["CRYSTAL_PATH"] ||= "lib:#{CRYSTAL_STDLIB_PATH}"
end

# Semantic inference mode: read Crystal source and report the types Crystal
# infers for it. This is the feedback half of the two-pass loop -- see
# src/generator/type_inference.cr.
if idx = ARGV.index("--infer")
  path = ARGV[idx + 1]?
  unless path && File.exists?(path)
    STDERR.puts "railcar --infer: no such file: #{path.inspect}"
    exit 1
  end

  result = Railcar::TypeInference.run(File.read(path), path)
  if error = result.error
    STDERR.puts "railcar: semantic analysis failed: #{error.lines.first?}"
    exit 2
  end

  puts JSON.build(indent: 2) { |json| result.types.to_json(json) }
  STDERR.puts "railcar: resolved #{result.size} type(s) across #{result.types.size} method(s)"
  exit 0
end

# Single-file mode: translate one Ruby file to Crystal on stdout.
#
#   railcar --emit file.rb          # Crystal source on stdout
#   railcar --emit file.rb --stats  # also print the triage list on stderr
#
# Translation never aborts on a construct it does not understand: the output
# is always produced, and every approximation is marked inline with a
# TODO(railcar ...) comment. This is the entry point the conformance harness
# uses, and the most direct way to see what the transpiler does with a file.
# Runtime type observations (see tools/observe.rb). Optional: without them,
# untyped parameters stay untyped.
annotations_path = begin
  index = ARGV.index("--annotations")
  if index
    value = ARGV[index + 1]?
    ARGV.delete_at(index + 1)
    ARGV.delete_at(index)
    value
  end
end

observations_path = begin
  index = ARGV.index("--observations")
  if index
    value = ARGV[index + 1]?
    ARGV.delete_at(index + 1)
    ARGV.delete_at(index)
    value
  end
end

# Cross-file keyword definitions for project mode. `--keyword-defs FILE`
# supplies JSON from an external driver (tools/corpus.rb); project mode scans
# the tree itself.
keyword_defs_path = begin
  index = ARGV.index("--keyword-defs")
  if index
    value = ARGV[index + 1]?
    ARGV.delete_at(index + 1)
    ARGV.delete_at(index)
    value
  end
end

def load_keyword_defs(path : String?) : {Set(String), Bool}
  return {Set(String).new, false} unless path
  raw = JSON.parse(File.read(path))
  methods = Set(String).new
  raw["methods"]?.try(&.as_a).try(&.each { |m| methods << m.as_s })
  {methods, raw["initialize"]?.try(&.as_bool) || false}
end

# The translation pipeline, shared by single-file and project modes.
def transpile(source : String, path : String, observations_path : String?,
              annotations_path : String?, requires : Railcar::RequireRewriter? = nil,
              keyword_defs : {Set(String), Bool} = {Set(String).new, false},
              shim_collector : {Set(String), Set(String)}? = nil) : String
  Railcar::Notes.reset

  ast = Railcar::PrismTranslator.translate(source, path)
  context = Railcar::Pipeline::Context.load(observations_path, annotations_path, requires,
    keyword_methods: keyword_defs[0], initialize_keywords: keyword_defs[1])
  ast = Railcar::Pipeline.apply(ast, context)

  emitted = Railcar::Comments.emit(ast)
  emitted = Railcar::Prelude.inject(emitted, context.observed_classes)
  if collector = shim_collector
    # Project mode writes one shared shim file instead of prepending the same
    # core-type extensions to every emitted file.
    found, symbols = Railcar::Shims.find(ast)
    found.each { |name| collector[0] << name }
    symbols.each { |symbol| collector[1] << symbol }
  else
    emitted = Railcar::Shims.inject(emitted, ast)
  end
  formatted = if ENV["RAILCAR_NO_FORMAT"]?
                emitted
              else
                Crystal.format(emitted) rescue emitted
              end

  # Crystal's formatter rewrites `def f; yield; end` into `def f(&)`, and an
  # anonymous block argument makes the block *required* -- so a Ruby method that
  # yields optionally stops compiling the moment it is formatted. The `(&)` is
  # not something this translator emits, so removing it restores the intended
  # signature.
  formatted.gsub(/(\bdef\s+(?:self\.)?[^\s(]+)\(&\)/, "\\1")
end

if idx = ARGV.index("--emit")
  path = ARGV[idx + 1]?
  unless path && File.exists?(path)
    STDERR.puts "railcar --emit: no such file: #{path.inspect}"
    exit 1
  end

  source = File.read(path)
  Railcar::Notes.reset

  crystal = begin
    keyword_defs = load_keyword_defs(keyword_defs_path)
    transpile(source, path, observations_path, annotations_path, nil, keyword_defs)
  rescue ex
    # Unparseable input is the one case with nothing to emit.
    STDERR.puts "railcar: parse failed: #{ex.message}"
    STDERR.puts "railcar: emitting a stub for #{path}"
    "# railcar: could not parse #{path}\n# #{ex.message.try(&.gsub('\n', ' '))}\n"
  end

  print crystal
  print "\n" unless crystal.ends_with?('\n')

  if ARGV.includes?("--stats")
    if ARGV.includes?("--json")
      STDERR.puts(JSON.build(indent: 2) do |json|
        json.object do
          json.field "total", Railcar::Notes.all.size
          json.field "markers" do
            json.array do
              Railcar::Notes.summary.each do |marker, node_type, count, reason|
                json.object do
                  json.field "code", marker.split(' ').first
                  json.field "node_type", node_type
                  json.field "marker", marker
                  json.field "count", count
                  json.field "kind", Railcar::Notes.kind_for(node_type)
                  json.field "reason", reason
                end
              end
            end
          end
          json.field "occurrences" do
            json.array do
              Railcar::Notes.all.each do |note|
                json.object do
                  json.field "code", note.code
                  json.field "node_type", note.node_type
                  json.field "marker", note.marker
                  json.field "file", note.file
                  json.field "line", note.line
                  json.field "column", note.column
                  json.field "kind", Railcar::Notes.kind_for(note.node_type)
                  json.field "reason", note.reason
                end
              end
            end
          end
        end
      end)
    elsif Railcar::Notes.empty?
      STDERR.puts "railcar: fully translated (no approximations)"
    else
      STDERR.puts "railcar: #{Railcar::Notes.all.size} untranslated construct(s):"
      Railcar::Notes.summary.each do |marker, _node_type, count, reason|
        STDERR.puts "  #{marker}: #{count} -- #{reason}"
      end
    end
  end
  exit 0
end

# Project mode: transpile a directory tree, mirroring it.
#
#   railcar --project lib out/src
#
# Every .rb becomes a .cr at the same relative path, and `require` targets that
# name a file in the tree are rewritten to relative requires, so the result is a
# normal Crystal project rather than one amalgamated file.
if idx = ARGV.index("--project")
  src_dir = ARGV[idx + 1]?
  out_dir = ARGV[idx + 2]?
  unless src_dir && out_dir && Dir.exists?(src_dir)
    STDERR.puts "usage: railcar --project <source-dir> <output-dir>"
    exit 1
  end

  prefix = File.expand_path(src_dir) + "/"
  entries = [] of {String, String}
  Dir.glob(File.join(src_dir, "**", "*.rb")).sort.each do |path|
    # macOS leaves AppleDouble files beside anything copied from an archive;
    # they are not Ruby and must not become part of the tree.
    next if File.basename(path).starts_with?("._")
    relative = File.expand_path(path).sub(prefix, "")
    relative = relative[0...-3] if relative.ends_with?(".rb")
    entries << {path, relative}
  end

  if entries.empty?
    STDERR.puts "railcar --project: no .rb files under #{src_dir}"
    exit 1
  end

  # Every emitted file, keyed by its path without extension.
  files = {} of String => String
  entries.each { |entry| files[entry[1]] = entry[1] }

  # Keyword parameters are a whole-project property: one file's `new(...)`
  # may target a separate file's keyword signature.
  project_keywords = Set(String).new
  project_initialize_keywords = false
  entries.each do |entry|
    parsed = Railcar::PrismTranslator.translate(File.read(entry[0]), entry[0])
    found, found_init = Railcar::KeywordArguments.collect_keywords(parsed)
    project_keywords.concat(found)
    project_initialize_keywords ||= found_init
  rescue
    # Unparseable files already report a stub when transpiled below.
  end

  project_found = Set(String).new
  project_symbols = Set(String).new
  shim_collector = {project_found, project_symbols}
  written = 0
  entries.each do |entry|
    path = entry[0]
    relative = entry[1]
    target = File.join(out_dir, relative + ".cr")
    Dir.mkdir_p(File.dirname(target))

    rewriter = Railcar::RequireRewriter.new(files, relative)
    crystal = begin
      transpile(File.read(path), path, observations_path, annotations_path, rewriter,
        {project_keywords, project_initialize_keywords}, shim_collector)
    rescue ex
      STDERR.puts "railcar: parse failed: #{path}: #{ex.message}"
      "# railcar: could not parse #{path}\n"
    end

    File.write(target, crystal)
    written += 1
  end

  # Crystal requires a module to be defined before it is included, and Ruby
  # does not. A file that includes a module defined elsewhere may therefore need
  # a require its Ruby source never had.
  definers = {} of String => String
  entries.each do |entry|
    relative = entry[1]
    path = File.join(out_dir, relative + ".cr")
    next unless File.exists?(path)
    File.read(path).each_line do |line|
      match = line.match(/^\s*(?:module|class)\s+([A-Z]\w*)/)
      definers[match[1]] = relative if match
    end
  end

  entries.each do |entry|
    relative = entry[1]
    path = File.join(out_dir, relative + ".cr")
    next unless File.exists?(path)

    content = File.read(path)
    needed = [] of String
    content.each_line do |line|
      # The include target may be fully qualified; the definer map is keyed by
      # the simple name.
      match = line.match(/^\s*(?:include|extend)\s+([A-Z]\w*(?:::[A-Z]\w*)*)/)
      next unless match
      owner = definers[match[1].split("::").last]?
      next unless owner && owner != relative
      needed << owner unless needed.includes?(owner)
    end
    next if needed.empty?

    # Same relative-path arithmetic as the require rewriter.
    additions = needed.map do |owner|
      depth = relative.includes?('/') ? relative.count('/') + 1 : 0
      prefix = depth.zero? ? "./" : "./" + ("../" * depth)
      "require \"#{prefix}#{owner}\""
    end
    lines = content.lines
    insertion = lines.index { |l| !l.strip.empty? && !l.strip.starts_with?("#") } || 0
    merged = lines[0, insertion] + additions.map { |a| a + "\n" } + lines[insertion..]
    File.write(path, merged.join("\n"))
  end

  # Shims extend Crystal core types and define Railcar helpers. Putting them in
  # every emitted file defines the same extensions dozens of times; write one
  # shared file and require it from each translated file instead.
  shim_source = Railcar::Shims.source_for(project_found, project_symbols)
  unless shim_source.empty?
    shim_name = "__railcar_shims"
    File.write(File.join(out_dir, "#{shim_name}.cr"), shim_source + "\n")
    entries.each do |entry|
      relative = entry[1]
      path = File.join(out_dir, relative + ".cr")
      next unless File.exists?(path)
      content = File.read(path)
      depth = relative.count('/')
      prefix = depth.zero? ? "./" : "../" * depth
      require_line = "require \"#{prefix}#{shim_name}\""
      next if content.includes?(require_line)
      lines = content.lines
      insertion = lines.index { |l| !l.strip.empty? && !l.strip.starts_with?("#") } || 0
      merged = lines[0, insertion] + [require_line + "\n"] + lines[insertion..]
      File.write(path, merged.join("\n"))
    end
  end

  # On macOS volumes that emulate extended attributes with AppleDouble files,
  # writing each source can leave `._name` metadata siblings (including one for
  # each directory). They are not part of the generated project and make file
  # counts and globs noisy, so remove them after the tree is complete.
  Dir.glob(File.join(out_dir, "**", "._*"),
    match: File::MatchOptions.glob_default | File::MatchOptions::DotFiles).each do |sidecar|
    File.delete(sidecar)
  rescue
  end
  # The output directory itself was created in its parent; macOS also writes a
  # `._<dirname>` metadata sibling for it.
  expanded_out = File.expand_path(out_dir)
  parent_sidecar = File.join(File.dirname(expanded_out), "._#{File.basename(expanded_out)}")
  File.delete(parent_sidecar) if File.file?(parent_sidecar)

  STDERR.puts "railcar: wrote #{written} file(s) to #{out_dir}"
  exit 0
end

# Target aliases — maps flags and file extensions to canonical names.
TARGET_ALIASES = {
  "crystal" => "crystal",
  "cr"      => "crystal",
  "rbs"     => "rbs",
}

# Detect target from ARGV flags (--cr, --target=rbs, etc.)
target = "crystal"
ARGV.reject! do |arg|
  case arg
  when /^--target=(.+)$/
    name = TARGET_ALIASES[$1]?
    if name
      target = name
      true
    else
      STDERR.puts "Unknown target: #{$1}"
      STDERR.puts "Available targets: #{TARGET_ALIASES.keys.join(", ")}"
      exit 1
    end
  when /^--(.+)$/
    name = TARGET_ALIASES[$1]?
    if name
      target = name
      true
    else
      false # keep unknown flags (future use)
    end
  else
    false
  end
end

if ARGV.size < 2
  STDERR.puts "Usage: railcar [--target=<target>] <rails-app-dir> <output-dir>"
  STDERR.puts "Targets: crystal (default), rbs"
  STDERR.puts "Aliases: --cr, --crystal, --rbs"
  exit 1
end

rails_dir = ARGV[0]
output_dir = ARGV[1]

unless Dir.exists?(rails_dir)
  STDERR.puts "Rails app directory not found: #{rails_dir}"
  exit 1
end

case target
when "crystal"
  generator = Railcar::AppGenerator.new(rails_dir, output_dir)
  generator.generate
when "rbs"
  app = Railcar::AppModel.extract(rails_dir)
  Railcar::RbsGenerator.new(app, rails_dir).generate(output_dir)
end
