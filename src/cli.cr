require "./generator/app_generator"
require "./generator/rbs_generator"
require "./generator/source_parser"
require "./generator/prism_translator"
require "./filters/ruby_methods"
require "./filters/string_append"
require "./filters/index_access"
require "./filters/attribute_reads"
require "./filters/ivar_annotations"
require "./filters/require_rewriter"
require "./filters/method_missing"
require "./filters/constant_hoist"
require "./filters/require_guard"
require "./filters/struct_new"
require "./filters/reserved_methods"
require "./filters/conditional_arguments"
require "./filters/conditional_types"
require "./filters/hoist_defs"
require "./filters/recursive_lambdas"
require "./filters/proc_literals"
require "./filters/block_params"
require "./filters/optional_blocks"
require "./filters/top_level_includes"
require "./filters/forwardable"
require "./filters/module_functions"
require "./filters/class_ivars"
require "./filters/keyword_arguments"
require "./filters/argument_casts"
require "./filters/attribute_types"
require "./filters/nil_stripping"
require "./filters/unsupported_stubs"
require "./filters/empty_collection_types"
require "./filters/apply_observations"
require "./filters/parameter_types"
require "./generator/observation_types"
require "./generator/prelude"
require "./generator/shims"
require "./generator/type_inference"
require "json"
require "./generator/comment_emitter"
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

# The translation pipeline, shared by single-file and project modes.
def transpile(source : String, path : String, observations_path : String?,
              annotations_path : String?, requires : Railcar::RequireRewriter? = nil) : String
  Railcar::Notes.reset

  ast = Railcar::PrismTranslator.translate(source, path)
  ast = requires.transform(ast) if requires

  if annotations = annotations_path
    ast = ast.transform(Railcar::IvarAnnotations.new(Railcar::IvarAnnotations.load(annotations)))
  end

  # Order matters: keyword folding runs first, or it would rewrite the named
  # argument in a call that a later pass generated.
  # Before KeywordArguments: Struct.new(keyword_init: true) must still have its
  # named argument rather than having it folded into a positional Hash.
  ast = ast.transform(Railcar::StructNew.new)
  ast = ast.transform(Railcar::KeywordArguments.new)
  ast = ast.transform(Railcar::Forwardable.new)
  ast = ast.transform(Railcar::ModuleFunctions.new)
  ast = ast.transform(Railcar::ClassIvars.new)
  ast = ast.transform(Railcar::TopLevelIncludes.new)
  ast = ast.transform(Railcar::RecursiveLambdas.new)
  # After RecursiveLambdas so that call-site types are already applied to
  # recursive lambdas; this pass handles plain lambdas/procs and `->` literals.
  ast = ast.transform(Railcar::ProcLiterals.new)
  ast = ast.transform(Railcar::BlockParams.new)
  ast = ast.transform(Railcar::OptionalBlocks.new)
  ast = ast.transform(Railcar::MethodMissing.new)
  # Before ConstantHoist: a require guard wrapping a constant assignment must
  # be unwrapped first, or the assignments get hoisted out of both branches and
  # collide.
  ast = ast.transform(Railcar::RequireGuard.new)
  ast = ast.transform(Railcar::ConstantHoist.new)
  ast = ast.transform(Railcar::ReservedMethods.new)
  ast = ast.transform(Railcar::ConditionalTypes.new)
  ast = ast.transform(Railcar::HoistDefs.new)
  ast = ast.transform(Railcar::RubyMethods.new)
  ast = ast.transform(Railcar::IndexAccess.new)
  ast = ast.transform(Railcar::AttributeReads.new)
  # After AttributeReads: a bare `out << x` has to have become `@out` first,
  # or the assignment this pass emits would write to a local instead.
  ast = ast.transform(Railcar::StringAppend.new)

  observed_returns = {} of String => String
  observed_classes = Set(String).new
  if observations = observations_path
    loaded = Railcar::ObservationTypes.load(observations)
    ast = ast.transform(Railcar::ApplyObservations.new(loaded))
    ast = ast.transform(Railcar::AttributeTypes.new(loaded))
    observed_returns = loaded.returns
    observed_classes = loaded.observed_classes
  end

  ast = Railcar::EmptyCollectionTypes.apply(ast, observed_returns)
  ast = ast.transform(Railcar::ArgumentCasts.new)
  ast = ast.transform(Railcar::ParameterTypes.new)
  ast = ast.transform(Railcar::NilStripping.new)
  ast = ast.transform(Railcar::UnsupportedStubs.new)

  # Last, deliberately: it inserts assignments into statement lists, and any
  # later pass that rebuilds an Expressions would undo the hoist.
  ast = ast.transform(Railcar::ConditionalArguments.new)

  emitted = Railcar::Comments.emit(ast)
  emitted = Railcar::Prelude.inject(emitted, observed_classes)
  emitted = Railcar::Shims.inject(emitted, ast)
  formatted = Crystal.format(emitted) rescue emitted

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
    transpile(source, path, observations_path, annotations_path)
  rescue ex
    # Unparseable input is the one case with nothing to emit.
    STDERR.puts "railcar: parse failed: #{ex.message}"
    STDERR.puts "railcar: emitting a stub for #{path}"
    "# railcar: could not parse #{path}\n# #{ex.message.try(&.gsub('\n', ' '))}\n"
  end

  print crystal
  print "\n" unless crystal.ends_with?('\n')

  if ARGV.includes?("--stats")
    if Railcar::Notes.empty?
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

  written = 0
  entries.each do |entry|
    path = entry[0]
    relative = entry[1]
    target = File.join(out_dir, relative + ".cr")
    Dir.mkdir_p(File.dirname(target))

    rewriter = Railcar::RequireRewriter.new(files, relative)
    crystal = begin
      transpile(File.read(path), path, observations_path, annotations_path, rewriter)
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
