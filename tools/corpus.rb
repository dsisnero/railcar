#!/usr/bin/env ruby
# frozen_string_literal: true

# Fetch and survey a corpus of real Ruby gems.
#
# Two tiers, because they answer different questions:
#
#   DRIVER gems are pure Ruby, dependency-free, deterministic, and string-in /
#   string-out. They can therefore be *executed*: transpile, compile, run a
#   driver script, and diff the output against Ruby's. This is the only tier
#   that can move the conformance number past COMPILE into RUN and MATCH.
#
#   CENSUS gems are too big, too dependency-heavy, or too non-deterministic to
#   execute, but still exercise real Ruby. They are only translated, to count
#   which constructs are missing. No compilation, no oracle.
#
# Reading the census: counts cascade. A marker is recorded for the unhandled
# node AND for every unmodelled descendant it falls back over, so
# InterpolatedRegularExpressionNode drags EmbeddedStatementsNode with it even
# though plain string interpolation is fully supported. Fix the parent and the
# children disappear. When two markers always appear together, treat the outer
# one as the real gap.
#
# Nothing here is committed: corpus/ is gitignored. HexaPDF in particular is
# AGPL-3.0, so it must never be vendored, only fetched on demand.
#
#   ruby tools/corpus.rb fetch            # download the corpus
#   ruby tools/corpus.rb census           # marker census over every lib/*.rb
#   ruby tools/corpus.rb census hexapdf   # just one gem
#   ruby tools/corpus.rb                  # fetch + census

require "fileutils"
require "json"
require "open3"
require "prism"

ROOT   = File.expand_path("..", __dir__)
CORPUS = File.join(ROOT, "corpus")
RAILCAR = File.join(ROOT, "build", "railcar")

# Pinned: a corpus that drifts makes regressions indistinguishable from
# upstream changes.
#
# `repo`/`ref` matter for driver gems: the published .gem excludes the test
# suite, and the test suite is what produces runtime type observations. Cloning
# the repo at a tag is the normal porting flow, so it is the default here.
GEMS = [
  # --- driver tier: executable, oracle-able ---
  { name: "builder",        version: "3.3.0",  tier: :driver,
    repo: "https://github.com/jimweirich/builder.git",     ref: "v3.3.0" },
  { name: "terminal-table", version: "4.1.0",  tier: :driver,
    repo: "https://github.com/tj/terminal-table.git",      ref: "v4.1.0" },
  { name: "mustache",       version: "1.1.3",  tier: :driver,
    repo: "https://github.com/mustache/mustache.git",      ref: "v1.1.3" },
  { name: "kramdown",       version: "2.6.1",  tier: :driver,
    repo: "https://github.com/gettalong/kramdown.git",     ref: "2.6.1" },
  { name: "liquid",         version: "5.14.1", tier: :driver,
    repo: "https://github.com/Shopify/liquid.git",         ref: "v5.14.1" },

  # --- census tier: translate only ---
  # Rails-engine code: modern, idiomatic, and heavily framework-dependent.
  # Useful precisely because it exercises patterns the standalone gems do not,
  # and cannot be executed without ActiveRecord.
  # Sequel: 311 files, 75k lines, 34 files with define_method and 9 with
  # method_missing. The hardest real-world test available for a pure-Ruby gem,
  # and a counterweight to solid_cache's clean result.
  { name: "sequel", version: "5.0.0", tier: :census,
    repo: "https://github.com/jeremyevans/sequel.git",      ref: "master" },
  { name: "solid_cache", version: "1.0.0",  tier: :census,
    repo: "https://github.com/rails/solid_cache.git",       ref: "main" },
  { name: "hexapdf",        version: "1.12.1", tier: :census, license: "AGPL-3.0",
    repo: "https://github.com/gettalong/hexapdf.git",      ref: "v1.12.1" },
  { name: "rouge",          version: "5.1.0",  tier: :census,
    repo: "https://github.com/rouge-ruby/rouge.git",       ref: "v5.1.0" },
  # ruby-lsp is the main consumer of Ruby's own type tooling: its repository
  # ships Sorbet/Tapioca RBIs and uses RBS through its indexer, making it the
  # real-world probe for bringing Ruby type information into a Crystal port.
  { name: "ruby-lsp",       version: "0.26.11", tier: :census,
    repo: "https://github.com/Shopify/ruby-lsp.git",       ref: "v0.26.11" },
]

# A driver forces the gem's own code to be instantiated and exercised. Without
# one, Crystal infers nothing for classes nobody constructs, and a broken gem
# reports a clean build.
DRIVERS = {
  "builder" => <<~CR,
    xml = Builder::XmlMarkup.new
    xml.name("Ada")
    puts xml.target!
    CR
  "terminal-table" => <<~CR,
    table = Terminal::Table.new({:headings => ["Name", "Age"], :rows => [["Ada", 36]]})
    puts table
    CR
  "mustache" => <<~CR,
    puts Mustache.render("Hello {{name}}!", {:name => "Ada"})
    CR
  "kramdown" => <<~CR,
    puts Kramdown::Document.new("# Hi\n\nthere").to_html
    CR
  "liquid" => <<~CR,
    puts Liquid::Template.parse("Hello {{ name | upcase }}!").render({"name" => "Ada"})
    CR
}

# Clones live beside the unpacked gems so both can coexist.
def gem_dir(gem)
  clone = File.join(CORPUS, "#{gem[:name]}-git")
  return clone if Dir.exist?(clone)
  File.join(CORPUS, "#{gem[:name]}-#{gem[:version]}")
end

def run(*cmd, chdir: ROOT)
  out, status = Open3.capture2e(*cmd, chdir: chdir)
  [out, status.success?]
end

def fetch(gem)
  dir = gem_dir(gem)
  return dir if Dir.exist?(dir)

  FileUtils.mkdir_p(CORPUS)

  if repo = gem[:repo]
    clone = File.join(CORPUS, "#{gem[:name]}-git")
    args = ["git", "clone", "--depth", "1"]
    args += ["--branch", gem[:ref]] if gem[:ref]
    args += [repo, clone]
    out, ok = run(*args)
    abort "clone #{gem[:name]} failed:\n#{out}" unless ok
    return clone
  end

  out, ok = run("gem", "fetch", gem[:name], "--version", gem[:version], chdir: CORPUS)
  abort "fetch #{gem[:name]} failed:\n#{out}" unless ok

  out, ok = run("gem", "unpack", "#{gem[:name]}-#{gem[:version]}.gem", chdir: CORPUS)
  abort "unpack #{gem[:name]} failed:\n#{out}" unless ok
  dir
end

def census(gem, dir)
  files = Dir.glob(File.join(dir, "lib", "**", "*.rb")).sort
  return nil if files.empty?

  counts = Hash.new(0)
  clean = 0

  files.each do |file|
    # The emitted program is stdout; the marker summary is stderr.
    _stdout, stderr, _status = Open3.capture3(RAILCAR, "--emit", file, "--stats")
    markers = stderr.scan(/^  (T\d{3} \w+): (\d+)/)
    if markers.empty?
      clean += 1
    else
      markers.each { |marker, n| counts[marker] += n.to_i }
    end
  end

  { gem: gem, files: files.size, clean: clean, counts: counts }
end

# --- project mode -------------------------------------------------------
#
# Translating a gem means more than translating its files individually: the
# results have to link up. Rather than mirror the tree and rewrite requires
# (gem require paths don't match filenames -- `builder/xmlmarkup` lives in
# xml_markup.rb), the files are concatenated in require order with the require
# lines stripped. One file in, one file out, no path mapping.
#
# This stops at COMPILE. Executing additionally needs an entry point and a
# driver that compares against Ruby, which only makes sense once a gem builds.
def topsort(nodes, deps)
  order = []
  seen = {}
  visit = lambda do |n|
    return if seen[n]
    seen[n] = true
    (deps[n] || []).each { |d| visit.call(d) }
    order << n
  end
  nodes.each { |n| visit.call(n) }
  order
end

def constant_path_name(node)
  case node
  when Prism::ConstantReadNode
    node.name.to_s
  when Prism::ConstantPathNode
    parent = node.parent
    parent ? "#{constant_path_name(parent)}::#{node.name}" : "::#{node.name}"
  end
end

def scan_constants(node, scope, file, definitions, class_defs, references)
  return unless node

  case node
  when Prism::ModuleNode, Prism::ClassNode
    path = constant_path_name(node.constant_path)
    return unless path
    full = if path.start_with?("::")
             path[2..]
           else
             (scope.empty? ? path : "#{scope.join("::")}::#{path}")
           end
    definitions << full
    if node.is_a?(Prism::ClassNode)
      class_defs << [full, !node.superclass.nil?]
      if superclass = node.superclass
        if name = constant_path_name(superclass)
          references << [name, scope.dup]
        end
      end
    end
    if body = node.body
      scan_constants(body, full.split("::"), file, definitions, class_defs, references)
    end
    return
  when Prism::CallNode
    if (node.name == :include || node.name == :extend) && node.receiver.nil?
      (node.arguments&.arguments || []).each do |arg|
        if name = constant_path_name(arg)
          references << [name, scope.dup]
        end
      end
    end
  end

  node.compact_child_nodes.each do |child|
    scan_constants(child, scope, file, definitions, class_defs, references)
  end
end

def constant_kinds(source, scope, kinds, file)
  stack = [[source, scope]]
  until stack.empty?
    node, current_scope = stack.pop
    next unless node
    case node
    when Prism::ModuleNode, Prism::ClassNode
      path = constant_path_name(node.constant_path)
      next unless path
      full = if path.start_with?("::")
               path[2..]
             else
               (current_scope.empty? ? path : "#{current_scope.join("::")}::#{path}")
             end
      kinds[full] = node.is_a?(Prism::ModuleNode) ? :module : :class
      if body = node.body
        stack << [body, full.split("::")]
      end
    else
      node.compact_child_nodes.each { |child| stack << [child, current_scope] }
    end
  end
  kinds
end

def types_in(dir)
  kinds = {}
  Dir.glob(File.join(dir, "lib", "**", "*.rb")).sort.each do |file|
    constant_kinds(Prism.parse(File.read(file)).value, [], kinds, file)
  end
  kinds
end

def resolve_constant(name, scope, definitions)
  if name.start_with?("::")
    return definitions[name[2..]]&.first
  end
  scope.length.downto(0) do |depth|
    candidate = (scope[0, depth] + [name]).join("::")
    if owner = definitions[candidate]&.first
      return owner
    end
  end
  nil
end

# Methods declared with keyword parameters anywhere in the gem. A per-file
# translator cannot see a keyword call into a sibling file; scan the tree and
# pass the result to each emit.
def keyword_defs_for(dir)
  methods = []
  init = false
  Dir.glob(File.join(dir, "lib", "**", "*.rb")).sort.each do |file|
    next if File.basename(file).start_with?("._")
    queue = [Prism.parse(File.read(file)).value]
    until queue.empty?
      node = queue.shift
      if node.is_a?(Prism::DefNode)
        params = node.parameters
        if params
          has_keywords = params.keywords.any? || params.keyword_rest
          if has_keywords
            methods << node.name.to_s
            init = true if node.name == :initialize
          end
        end
      end
      queue.concat(node.compact_child_nodes)
    end
  end
  { "methods" => methods.uniq, "initialize" => init }
end

def lib_layout(dir)
  lib = File.join(dir, "lib")
  files = Dir.glob(File.join(lib, "**", "*.rb")).sort.reject do |file|
    File.basename(file).start_with?("._")
  end
  return { lib: lib, rel: [], deps: {} } if files.empty?

  rel = files.map { |f| f.sub("#{lib}/", "") }
  # Requires are matched ignoring underscores: builder/xmlmarkup => xml_markup.rb
  by_key = rel.to_h { |r| [r.sub(/\.rb$/, "").downcase.delete("_"), r] }

  # Which file defines each constant. Crystal requires a module to be defined
  # *before* it is included or extended, and a superclass before its subclass
  # (Ruby does not care about declaration order), so include/extend/superclass
  # edges have to participate in the ordering, not just requires.
  #
  # Names are resolved lexically, as Ruby and Crystal both do: inside
  # Kramdown::Parser, `Kramdown` means Kramdown::Parser::Kramdown first, and
  # only if that does not exist does it fall back to top-level Kramdown. A
  # leading `::` skips the relative search. A regex could see the names but not
  # the nesting, and kramdown has both a Kramdown module and a
  # Kramdown::Parser::Kramdown class.
  definitions = Hash.new { |h, k| h[k] = [] }
  class_defs = Hash.new { |h, k| h[k] = [] }
  references = Hash.new { |h, k| h[k] = [] }
  rel.each do |r|
    text = File.read(File.join(lib, r))
    file_defs = []
    file_class_defs = []
    file_refs = []
    scan_constants(Prism.parse(text).value, [], r, file_defs, file_class_defs, file_refs)
    file_defs.each { |name| definitions[name] << r }
    file_class_defs.each { |name, has_superclass| class_defs[name] << [r, has_superclass] }
    references[r] = file_refs
  end

  # A class reopened across files must have its defining file (the one with the
  # superclass) first in Crystal; reopening a class before its superclass is
  # known is an error. Ruby does not care because `require` inside a class
  # body runs after the class has been opened, so the defining file's require
  # edge to a reopening file points the wrong way for Crystal -- drop that
  # require edge in favour of the class order.
  class_edges = Hash.new { |h, k| h[k] = [] }
  reopened = Hash.new { |h, k| h[k] = [] }
  class_defs.each do |name, entries|
    files = entries.map(&:first).uniq
    next if files.size < 2
    primary = entries.find { |_, has_super| has_super }&.first || files.first
    files.each do |f|
      next if f == primary
      class_edges[f] << primary
      reopened[primary] << f
    end
  end

  deps = {}
  rel.each do |r|
    text = File.read(File.join(lib, r))
    requires = text.scan(/^\s*require\s+["']([^"']+)["']/).flatten
    edges = requires.filter_map { |t| by_key[t.downcase.delete("_")] }
    edges.reject! { |owner| reopened[r].include?(owner) }
    edges.concat(class_edges[r])
    references[r].each do |name, scope|
      owner = resolve_constant(name, scope, definitions)
      edges << owner if owner && owner != r
    end
    deps[r] = edges.uniq
  end

  { lib: lib, rel: rel, deps: deps }
end

def meaningful_ruby_file?(text)
  queue = [Prism.parse(text).value]
  until queue.empty?
    node = queue.shift
    case node
    when Prism::ClassNode, Prism::ModuleNode, Prism::DefNode,
         Prism::SingletonClassNode, Prism::ConstantWriteNode,
         Prism::ConstantPathWriteNode
      return true
    end
    queue.concat(node.compact_child_nodes)
  end
  false
end

# One Ruby translation unit made from the gem's files in dependency order.
# Some per-file knowledge (constructor signatures, keyword parameters, class
# paths) cannot be shared by separately emitted files; the port workflow uses
# this combined source so the normal pipeline sees the whole gem at once.
def combined_ruby_source(dir)
  layout = lib_layout(dir)
  return "" if layout[:rel].empty?
  lib = layout[:lib]
  order = topsort(layout[:rel], layout[:deps])
  parts = order.filter_map do |r|
    text = File.read(File.join(lib, r))
    next unless meaningful_ruby_file?(text)
    kept = text.lines.reject do |line|
      line.strip.match?(/\Arequire\s*[\(\'"]/) ||
        line.strip.match?(/\Arequire_relative\s*[\(\'"]/) ||
        line.strip.start_with?("require ", "require_relative ", "require(")
    end
    "# source: #{r}\n" + kept.join
  end
  parts.join("\n\n") + "\n"
end

def project(gem, dir, annotations: nil, shims: nil, drop_requires: [], driver: nil)
  layout = lib_layout(dir)
  lib = layout[:lib]
  rel = layout[:rel]
  deps = layout[:deps]
  return { gem: gem, files: 0, status: "no lib files" } if rel.empty?

  out = File.join(ROOT, "build", "corpus", gem[:name])
  FileUtils.rm_rf(out)
  FileUtils.mkdir_p(out)

  keyword_defs_path = File.join(ROOT, "build", "corpus", "#{gem[:name]}.keywords.json")
  FileUtils.mkdir_p(File.dirname(keyword_defs_path))
  File.write(keyword_defs_path, JSON.pretty_generate(keyword_defs_for(dir)))

  parts = []
  notes = 0
  topsort(rel, deps).each do |r|
    emit_args = [RAILCAR, "--emit", File.join(lib, r), "--keyword-defs", keyword_defs_path]
    emit_args += ["--observations", OBSERVATIONS] if OBSERVATIONS
    annotations_path = annotations || ANNOTATIONS
    emit_args += ["--annotations", annotations_path] if annotations_path
    stdout, stderr, status = Open3.capture3(*emit_args)
    next unless status.success?
    drop_requires.each do |gone|
      stdout = stdout.lines.reject { |l| l.strip == "require \"#{gone}\"" }.join
    end
    # Drop only `require "..."` / `require '...'` statements. A line like
    # `  require_column_widths_recalc` is a method call that happens to start
    # with the word "require"; rejecting by prefix silently emptied blocks.
    stdout = stdout.lines.reject { |l| l.strip.match?(/\Arequire\s+["']/) }.join
    notes += stderr.scan(/^  T\d{3}/).size
    parts << stdout
  end

  # Every emitted file injects the Railcar::Any alias when it needs it, so the
  # concatenation would redefine it. Keep the first definition, drop the rest.
  alias_line = parts.flat_map(&:lines).find { |l| l.start_with?("alias Railcar::Any") }
  parts = parts.map do |part|
    part.lines.reject { |l| l.start_with?("alias Railcar::Any") }.join
  end
  parts.unshift("#{alias_line}\n") if alias_line

  # A driver forces instantiation. Crystal infers instance variable types
  # lazily, so a library can compile cleanly while every class it defines fails
  # the moment something actually constructs one.
  parts.unshift(File.read(shims)) if shims && File.exist?(shims)

  driver_path = driver || DRIVER
  if driver_path && File.exist?(driver_path)
    parts << "\n" + File.read(driver_path)
  end

  src = File.join(out, "amalgamated.cr")
  File.write(src, parts.join("\n"))
  File.write(File.join(out, "compile.log"), "")

  _o, err, status = Open3.capture3("crystal", "build", "--no-debug", "-o",
                                   File.join(out, "app"), src, chdir: out)
  File.write(File.join(out, "compile.log"), err)

  errors = err.lines.grep(/Error:/).map(&:strip).uniq
  { gem: gem, files: parts.size, notes: notes,
    status: status.success? ? "COMPILES" : "compile error",
    error: errors.first, error_count: errors.size, log: err }
end

def combined_project(gem, dir, observations: nil, annotations: nil, post_shims: nil, driver: nil)
  out = File.join(ROOT, "build", "corpus", gem[:name])
  FileUtils.rm_rf(out)
  FileUtils.mkdir_p(out)

  ruby_source = combined_ruby_source(dir)
  combined_path = File.join(out, "combined.rb")
  File.write(combined_path, ruby_source)

  emit_args = [RAILCAR, "--emit", combined_path, "--stats"]
  emit_args += ["--observations", observations] if observations
  emit_args += ["--annotations", annotations] if annotations
  stdout, stderr, status = Open3.capture3(*emit_args)
  unless status.success?
    return { gem: gem, files: 0, notes: 0, status: "transpile error",
             error: stderr.lines.first&.strip || "railcar --emit failed",
             log: stderr, out: out }
  end
  notes = stderr.scan(/^  T\d{3}/).size

  parts = [stdout]
  if post_shims && File.exist?(post_shims)
    parts << "\n" + File.read(post_shims)
  end
  driver_path = driver || DRIVER
  if driver_path && File.exist?(driver_path)
    parts << "\n" + File.read(driver_path)
  end

  src = File.join(out, "amalgamated.cr")
  File.write(src, parts.join("\n"))
  File.write(File.join(out, "compile.log"), "")
  _o, err, build_status = Open3.capture3("crystal", "build", "--no-debug", "-o",
                                         File.join(out, "app"), src, chdir: out)
  File.write(File.join(out, "compile.log"), err)
  errors = err.lines.grep(/Error:/).map(&:strip).uniq
  { gem: gem, files: 1, notes: notes,
    status: build_status.success? ? "COMPILES" : "compile error",
    error: errors.first, error_count: errors.size, log: err, out: out }
end

def port_info(name)
  dir = File.join(ROOT, "tools", "ports", name)
  return nil unless Dir.exist?(dir)
  path = File.join(dir, "port.json")
  info = File.exist?(path) ? JSON.parse(File.read(path)) : {}
  info["dir"] = dir
  # Conventional artifact names remove boilerplate JSON edits: a port needs a
  # port.json only for overrides (prefix, require, non-default paths).
  {
    "driver" => "driver.rb",
    "observe" => "spec_driver.rb",
    "annotations" => "annotations.json",
    "shims" => "shims.cr",
  }.each do |key, default|
    next if info.key?(key)
    info[key] = default if File.exist?(File.join(dir, default))
  end
  info["require"] ||= name
  info["configured"] = File.exist?(path)
  info
end

def verify_port(gem)
  info = port_info(gem[:name])
  abort "no port directory for #{gem[:name]} (expected tools/ports/#{gem[:name]}/)" unless info

  dir = gem_dir(gem)
  fetch(gem) unless Dir.exist?(dir)

  out_dir = File.join(ROOT, "build", "corpus", gem[:name])
  FileUtils.mkdir_p(out_dir)
  observations = File.join(ROOT, "build", "corpus", "#{gem[:name]}.observations.json")
  if observe = info["observe"]
    observe_path = File.join(info["dir"], observe)
    args = ["ruby", File.join(ROOT, "tools", "observe.rb")]
    args += ["--prefix", info["prefix"]] if info["prefix"]
    args += ["--driver", observe_path, "--out", observations]
    out, ok = run(*args)
    unless ok
      puts format("%-16s observe failed", gem[:name])
      puts out.lines.last(20).join
      return false
    end
  end

  annotations = info["annotations"] ? File.join(info["dir"], info["annotations"]) : nil
  post_shims = info["shims"] ? File.join(info["dir"], info["shims"]) : nil
  driver = info["driver"] ? File.join(info["dir"], info["driver"]) : nil
  r = combined_project(gem, dir, observations: observations,
    annotations: annotations, post_shims: post_shims, driver: driver)
  if r[:error]
    puts format("%-16s %3d files  %s", gem[:name], r[:files], r[:status])
    puts "  #{r[:error]}"
    puts "  (full log: build/corpus/#{gem[:name]}/)" if r[:log]
    return false
  end

  driver_path = driver || File.join(out_dir, "driver.rb")
  ruby_args = ["ruby"]
  if req = info["require"]
    ruby_args += ["-I", File.join(dir, "lib"), "-r", req]
  end
  ruby_args << driver_path
  rb_out, rb_err, rb_status = Open3.capture3(*ruby_args, chdir: ROOT)
  cr_out, cr_err, cr_status = Open3.capture3(File.join(out_dir, "app"), chdir: out_dir)
  File.write(File.join(out_dir, "ruby.out"), rb_out)
  File.write(File.join(out_dir, "crystal.out"), cr_out)
  File.write(File.join(out_dir, "ruby.err"), rb_err)
  File.write(File.join(out_dir, "crystal.err"), cr_err)

  puts format("%-16s %3d files  %s  markers=%d", gem[:name], r[:files], r[:status], r[:notes])
  unless rb_status.success? && cr_status.success?
    puts "  driver failed: ruby=#{rb_status.exitstatus} crystal=#{cr_status.exitstatus}"
    puts cr_err.lines.first(10).join unless cr_err.empty?
    return false
  end
  unless rb_out == cr_out
    puts "  driver: MISMATCH (ruby vs crystal stdout)"
    diff, _ = Open3.capture2("diff", "-u", File.join(out_dir, "ruby.out"),
                             File.join(out_dir, "crystal.out"))
    puts diff.lines.first(40).join
    return false
  end
  puts "  driver: MATCH (#{rb_out.lines.size} lines)"
  true
end

command = ARGV[0] || "all"
only    = ARGV[1]&.start_with?("--") ? nil : ARGV[1]
OBSERVATIONS = begin
  idx = ARGV.index("--observations")
  idx ? ARGV[idx + 1] : nil
end
ANNOTATIONS = begin
  idx = ARGV.index("--annotations")
  idx ? ARGV[idx + 1] : nil
end
DRIVER = begin
  idx = ARGV.index("--driver")
  idx ? ARGV[idx + 1] : nil
end

abort "build/railcar not found — run `make` first" unless File.executable?(RAILCAR)

selected = only ? GEMS.select { |g| g[:name] == only } : GEMS
abort "unknown gem #{only.inspect}; known: #{GEMS.map { |g| g[:name] }.join(", ")}" if selected.empty?

selected.each { |g| fetch(g) } if %w[fetch all].include?(command)

# --- annotation loop ----------------------------------------------------
#
# Crystal reports exactly which instance variable it cannot infer, so the
# compiler can be used as an oracle: transpile, compile, read the names it
# complains about, declare those, repeat. Each declaration is marked with the
# compiler's own reason, so the result stays auditable.
#
# This does not make the program correct; it makes it compile. A Railcar::Any
# annotation is an admission, not a fix, and the marker says so.
def annotate(gem, dir, rounds: 15, driver: nil)
  # Outside the per-gem output directory: project() wipes that on every run,
  # which would delete the annotations between rounds.
  map_path = File.join(ROOT, "build", "corpus", "#{gem[:name]}.annotations.json")
  FileUtils.mkdir_p(File.dirname(map_path))
  annotations = File.exist?(map_path) ? JSON.parse(File.read(map_path)) : {}

  rounds.times do |round|
    File.write(map_path, JSON.pretty_generate(annotations))
    $ANNOTATIONS_OVERRIDE = map_path
    r = project(gem, dir, annotations: map_path, driver: driver)
    return { gem: gem, status: "COMPILES", rounds: round, annotations: annotations } if r[:error].nil?

    # Two kinds of error carry a usable answer: one names a variable it cannot
    # infer, the other names a variable whose declared type is too narrow and
    # says exactly which type it is missing.
    changes = 0

    parse_inference_errors(r[:log]).each do |(klass, ivar)|
      next if annotations.dig(klass, ivar)
      (annotations[klass] ||= {})[ivar] = "Railcar::Any"
      changes += 1
    end

    # The pattern captures ivar first, then the class.
    parse_mismatch_errors(r[:log]).each do |(ivar, klass, declared, offending)|
      existing = annotations.dig(klass, ivar)
      widened = [declared, offending].reject { |t| t.nil? || t.empty? }.uniq.join(" | ")
      next if existing == widened
      (annotations[klass] ||= {})[ivar] = widened
      changes += 1
    end

    if changes.zero?
      return { gem: gem, status: "stuck", error: r[:error], rounds: round, annotations: annotations }
    end
  end

  { gem: gem, status: "gave up", rounds: rounds, annotations: annotations }
end

# "can't infer the type of instance variable '@x' of A::B"
# "instance variable '@x' of A::B was inferred to be Nil"
def parse_inference_errors(log)
  return [] if log.nil?
  found = log.scan(/can't infer the type of instance variable '?(@?\w+)'? of ([A-Z]\w*(?:::[A-Z]\w*)*)/)
  found += log.scan(/instance variable '?(@?\w+)'? of ([A-Z]\w*(?:::[A-Z]\w*)*) was inferred to be Nil/)
  found.map { |ivar, klass| [klass, ivar] }.uniq
end

# "instance variable '@x' of A::B must be (T), not U" -- the compiler names both
# the type it has and the one it is missing, so the union of the two is exactly
# what the variable needs.
def parse_mismatch_errors(log)
  return [] if log.nil?
  log.scan(/instance variable '?(@?\w+)'? of ([A-Z]\w*(?:::[A-Z]\w*)*) must be (.+?), not (.+)$/)
end

# --- missing API surface -------------------------------------------------
#
# A gem's dependency is not needed in full: only the surface the port actually
# calls. The compiler names each missing piece precisely, so the same loop that
# annotates instance variables can enumerate (and optionally stub) the API a
# missing gem must offer.
#
# Stubs raise at runtime and are marked, so they never masquerade as working
# code -- they exist to turn "the build stops here" into "here is the surface
# you need, and the rest of the program runs".

# "unicode/display_width" => "Unicode::DisplayWidth"
def constant_for_require(path)
  path.split("/").map { |part| part.split("_").map(&:capitalize).join }.join("::")
end

def parse_missing_api(log)
  return [] if log.nil?
  missing = []
  log.scan(/can't find file '([^']+)'/) { |m| missing << [:require_file, m[0], nil] }
  # Crystal prints a global path with its leading :: (`undefined constant
  # ::Rouge::Formatter`); the stub is keyed without it.
  log.scan(/undefined constant (?:::)?([A-Z]\w*(?:::[A-Z]\w*)*)/) { |m| missing << [:constant, m[0], nil] }
  log.scan(/undefined method '([^']+)' for ([A-Z]\w*(?:::[A-Z]\w*)*)/) { |m| missing << [:method, m[1], m[0]] }
  missing.uniq
end

# Crystal's built-in value types are structs; reopening one as a class is an
# error ("Nil is not a class, it's a struct").
BUILTIN_STRUCTS = %w[Nil Bool Int8 Int16 Int32 Int64 UInt8 UInt16 UInt32 UInt64
                    Float32 Float64 Char].freeze

def stub_source(missing, kinds = {})
  lines = []
  missing.each do |(kind, name, method)|
    if kind == :require_file
      path = name
      parts = constant_for_require(path).split("::")
      index = 0
      parts.each_with_index do |part, depth|
        lines << "#{"  " * depth}module #{part}"
        index = depth
      end
      lines << "#{"  " * (index + 1)}# shim for require \"#{path}\""
      index.downto(0) { |i| lines << "#{"  " * i}end" }
    elsif kind == :constant
      # A plain class works as a namespace and as a receiver for class methods.
      parts = name.split("::")
      prefix = []
      parts[0...-1].each_with_index do |part, index|
        prefix << part
        keyword = kinds[prefix.join("::")] == :module ? "module" : "class"
        lines << "#{"  " * index}#{keyword} #{part}"
      end
      lines << "#{"  " * (parts.size - 1)}class #{parts.last}"
      lines << "#{"  " * (parts.size - 1)}end"
      (parts.size - 2).downto(0) { |i| lines << "#{"  " * i}end" }
    else
      next unless method
      owner = name
      keyword = if kinds[owner] == :module
                  "module"
                elsif BUILTIN_STRUCTS.include?(owner)
                  "struct"
                else
                  "class"
                end
      lines << "#{keyword} #{owner}"
      # Crystal setters take exactly one parameter, so a stubbed `x=` cannot be
      # a splat.
      if method.end_with?("=")
        lines << "  def self.#{method}(value : Railcar::Any) : Railcar::Any"
        lines << "    raise NotImplementedError.new(\"railcar shim: #{owner}.#{method}\")"
        lines << "  end"
      else
        lines << "  def self.#{method}(*args, **opts) : Railcar::Any"
        lines << "    raise NotImplementedError.new(\"railcar shim: #{owner}.#{method}\")"
        lines << "  end"
        # Ruby methods may be called either way; a Crystal method with a block
        # parameter insists on one, so a second overload accepts the block.
        lines << "  def self.#{method}(*args, **opts, &block) : Railcar::Any"
        lines << "    raise NotImplementedError.new(\"railcar shim: #{owner}.#{method}\")"
        lines << "  end"
      end
      lines << "end"
    end
  end
  lines.join("\n") + "\n"
end

def api_surface(gem, dir, annotations: nil, driver: nil)
  shims_path = File.join(ROOT, "build", "corpus", "#{gem[:name]}.shims.cr")
  surface = []
  dropped = []
  kinds = types_in(dir)
  status = "gave up"

  15.times do |round|
    File.write(shims_path, stub_source(surface, kinds))
    dropped += surface.select { |e| e[0] == :require_file }.map { |e| e[1] }
    r = project(gem, gem_dir(gem), annotations: annotations || ANNOTATIONS,
                shims: shims_path, drop_requires: dropped, driver: driver)
    if r[:error].nil?
      status = "COMPILES"
      break
    end

    missing = parse_missing_api(r[:log])
    new_ones = missing.reject { |entry| surface.include?(entry) }
    if new_ones.empty?
      status = "stuck"
      break
    end
    surface.concat(new_ones)
  end

  { gem: gem, status: status, surface: surface }
end

if command == "api"
  ARGV.delete("api")
  name = ARGV[0]
  gem = GEMS.find { |g| g[:name] == name }
  abort "unknown gem #{name.inspect}" unless gem
  r = api_surface(gem, gem_dir(gem))
  puts format("%-16s %s", r[:gem][:name], r[:status])
  puts "Missing API surface (#{r[:surface].size}):"
  r[:surface].each do |(kind, name, method)|
    puts kind == :constant ? "  module/class #{name}" : "  #{name}.#{method}"
  end
  exit 0
end

if command == "annotate"
  ARGV.delete("annotate")
  name = ARGV[0]
  gem = GEMS.find { |g| g[:name] == name }
  abort "unknown gem #{name.inspect}" unless gem
  r = annotate(gem, gem_dir(gem))
  puts format("%-16s %s after %d round(s)", r[:gem][:name], r[:status], r[:rounds])
  puts "  #{r[:error]}" if r[:error]
  total = r[:annotations].values.sum(&:size)
  puts "  #{total} instance variable(s) annotated" if total > 0
  exit 0
end

# Drive one gem as far as the compiler will take it, applying whichever fix the
# current error supports: an instance-variable annotation, a mismatch widening,
# or a stub for a missing API. Alternating matters -- a gem stops on an
# inference error first, then a missing require, then another inference error,
# so running the loops separately wastes their rounds.
def drive(gem, dir, driver: nil, rounds: 20)
  annotations_path = File.join(ROOT, "build", "corpus", "#{gem[:name]}.annotations.json")
  shims_path = File.join(ROOT, "build", "corpus", "#{gem[:name]}.shims.cr")
  annotations = {}
  surface = []
  dropped = []
  kinds = types_in(dir)

  log = nil
  error = nil
  last_round = 0

  rounds.times do |round|
    last_round = round
    File.write(annotations_path, JSON.pretty_generate(annotations))
    File.write(shims_path, stub_source(surface, kinds))
    r = project(gem, dir, annotations: annotations_path, shims: shims_path,
                drop_requires: dropped, driver: driver)
    log = r[:log]
    error = r[:error]
    return { gem: gem, annotations: annotations, surface: surface, rounds: round, error: nil } if error.nil?

    changed = 0

    parse_inference_errors(log).each do |(klass, ivar)|
      next if annotations.dig(klass, ivar)
      (annotations[klass] ||= {})[ivar] = "Railcar::Any"
      changed += 1
    end

    parse_mismatch_errors(log).each do |(ivar, klass, declared, offending)|
      widened = [declared, offending].uniq.join(" | ")
      next if annotations.dig(klass, ivar) == widened
      (annotations[klass] ||= {})[ivar] = widened
      changed += 1
    end

    new_api = parse_missing_api(log).reject { |entry| surface.include?(entry) }
    unless new_api.empty?
      surface.concat(new_api)
      changed += new_api.size
    end

    break if changed.zero?
  end

  { gem: gem, annotations: annotations, surface: surface, rounds: last_round, error: error }
end

if command == "port-init"
  abort "usage: ruby tools/corpus.rb port-init <gem>" unless only
  selected.each do |gem|
    dir = File.join(ROOT, "tools", "ports", gem[:name])
    source_dir = gem_dir(gem)
    source_dir = fetch(gem) unless Dir.exist?(source_dir)
    FileUtils.mkdir_p(dir)

    driver_path = File.join(dir, "driver.rb")
    unless File.exist?(driver_path)
      driver = DRIVERS[gem[:name]]
      abort "no DRIVERS entry for #{gem[:name]}; add one in tools/corpus.rb first" unless driver
      File.write(driver_path, driver)
    end

    prefix = begin
      script = DRIVERS[gem[:name]].to_s
      if match = script.match(/\b([A-Z][A-Za-z0-9_]*)(?:::|\b)/)
        match[1]
      else
        gem[:name].split(/[-_]/).map(&:capitalize).join
      end
    end

    port_path = File.join(dir, "port.json")
    unless File.exist?(port_path)
      File.write(port_path, JSON.pretty_generate({
        "prefix" => prefix,
        "require" => gem[:name],
      }) + "\n")
    end

    spec_driver_path = File.join(dir, "spec_driver.rb")
    unless File.exist?(spec_driver_path)
      gem_name = File.basename(source_dir)
      if Dir.exist?(File.join(source_dir, "spec"))
        File.write(spec_driver_path, <<~RUBY)
          # Runs the gem's RSpec suite under tools/observe.rb.
          root = File.expand_path("../../..", __dir__)
          gem_root = File.join(root, "corpus", "#{gem_name}")
          $LOAD_PATH.unshift File.join(gem_root, "lib")
          $LOAD_PATH.unshift File.join(gem_root, "spec")
          require "rspec/core"
          Dir.chdir(gem_root) do
            exit RSpec::Core::Runner.run(["spec"], err = $stderr, out = $stdout)
          end
        RUBY
      elsif Dir.exist?(File.join(source_dir, "test")) &&
            File.exist?(File.join(source_dir, "test", "test_helper.rb"))
        File.write(spec_driver_path, <<~RUBY)
          # Runs the gem's Minitest suite synchronously under tools/observe.rb.
          root = File.expand_path("../../..", __dir__)
          gem_root = File.join(root, "corpus", "#{gem_name}")
          $LOAD_PATH.unshift File.join(gem_root, "lib")
          $LOAD_PATH.unshift File.join(gem_root, "test")

          require "minitest"
          module Minitest
            def self.autorun
            end
          end

          Dir.chdir(gem_root) do
            require "test_helper"
            Dir.glob("test/{integration,unit}/**/*_test.rb").sort.each do |file|
              begin
                require File.expand_path(file)
              rescue LoadError => error
                warn "skip \#{file}: \#{error.message}"
              end
            end
            exit(Minitest.run(["--seed", "1"]))
          end
        RUBY
      end
    end

    notes_path = File.join(dir, "notes.md")
    unless File.exist?(notes_path)
      File.write(notes_path, <<~MARKDOWN)
        # #{gem[:name]} port notes

        Target: `#{gem[:name]}` #{gem[:version]} (source in `corpus/#{File.basename(source_dir)}`).

        ## Inputs

        - `driver.rb`: deterministic stdout oracle run under Ruby and Crystal.
        - `spec_driver.rb`: runs the gem's tests under `tools/observe.rb`.
        - `annotations.json`: ivar types supplied by compiler/observation evidence.
        - `shims.cr`: documented hand ports appended after translated classes.

        ## Hand ports and approximations

        Document every shim and remaining marker here as the port progresses.
      MARKDOWN
    end

    puts format("%-16s port scaffold -> %s", gem[:name], dir.sub("#{ROOT}/", ""))
  end
  exit 0
end

if command == "port"
  selected.each do |gem|
    info = port_info(gem[:name])
    unless info
      puts format("%-16s no port directory (expected tools/ports/%s/)", gem[:name], gem[:name])
      next
    end
    mode = info["configured"] ? "port.json + conventions" : "conventions only"
    puts format("%-16s %s", gem[:name], mode)
    puts "  directory:   #{info['dir'].sub("#{ROOT}/", '')}"
    puts "  prefix:      #{info['prefix'] || '(all classes)'}"
    puts "  require:     #{info['require']}"
    %w[driver observe annotations shims].each do |key|
      value = info[key] ? File.join(info["dir"], info[key]).sub("#{ROOT}/", "") : "(none)"
      puts format("  %-12s %s", "#{key}:", value)
    end
  end
  exit 0
end

if command == "verify"
  all_ok = true
  selected.each do |gem|
    all_ok = false unless verify_port(gem)
  end
  exit(all_ok ? 0 : 1)
end

# --- consolidated report -------------------------------------------------
#
# Runs both loops over every driver gem and prints one table, so the remaining
# work is a list rather than a hunt: what each gem needs annotated, what API it
# is missing, and where its build finally stops.
if command == "report"
  rows = []

  selected.select { |g| g[:tier] == :driver }.each do |gem|
    dir = gem_dir(gem)
    driver_path = File.join(ROOT, "build", "corpus", "#{gem[:name]}.driver.cr")
    FileUtils.mkdir_p(File.dirname(driver_path))
    File.write(driver_path, DRIVERS[gem[:name]] || "")

    r = drive(gem, dir, driver: driver_path)
    rows << r
  end

  puts format("%-16s %6s %8s %6s  %s", "gem", "ivars", "missing", "rounds", "status")
  rows.each do |r|
    status = r[:error].nil? ? "COMPILES" : "blocked"
    puts format("%-16s %6d %8d %6d  %s", r[:gem][:name], r[:annotations].values.sum(&:size),
                r[:surface].size, r[:rounds], status)
    puts "    #{r[:error]}" if r[:error]
    r[:surface].each do |(kind, name, method)|
      puts kind == :constant ? "      needs namespace #{name}" : "      needs #{name}.#{method}"
    end
  end
  exit 0
end

if command == "run"
  selected.each do |g|
    r = project(g, gem_dir(g))
    puts format("%-16s %3d files  %s", r[:gem][:name], r[:files], r[:status])
    puts "  #{r[:error]}" if r[:error]
    puts "  (full log: build/corpus/#{g[:name]}/)" if r[:log] && !r[:error].nil?
  end
  exit 0
end

# Mirrored project mode: unlike `project` above (which concatenates files into
# one amalgamated .cr for compilation), this runs `railcar --project` on each
# gem's lib directory so every .rb becomes a .cr at the same relative path.
if command == "projects"
  selected.each do |gem|
    dir = gem_dir(gem)
    dir = fetch(gem) unless Dir.exist?(dir)
    lib = File.join(dir, "lib")
    unless Dir.exist?(lib)
      warn "skip #{gem[:name]}: no lib directory in #{dir}"
      next
    end
    out = File.join(ROOT, "build", "projects", gem[:name])
    FileUtils.rm_rf(out)
    FileUtils.mkdir_p(out)
    stdout, stderr, status = Open3.capture3(RAILCAR, "--project", lib, out)
    files = Dir.glob(File.join(out, "**", "*.cr")).size
    unless status.success?
      warn "railcar --project failed for #{gem[:name]}:"
      warn stdout unless stdout.empty?
      warn stderr unless stderr.empty?
      exit 1
    end
    puts format("%-16s %3d files  %s", gem[:name], files,
                out.sub("#{ROOT}/", ""))
  end
  exit 0
end

if %w[census all].include?(command)
  results = selected.map { |g| census(g, gem_dir(g)) }.compact

  puts format("%-16s %6s %8s %8s  %s", "gem", "files", "clean", "markers", "tier")
  results.each do |r|
    total = r[:counts].values.sum
    puts format("%-16s %6d %8d %8d  %s",
      r[:gem][:name], r[:files], r[:clean], total,
      r[:gem][:tier].to_s + (r[:gem][:license] ? " (#{r[:gem][:license]})" : ""))
  end

  totals = Hash.new(0)
  results.each { |r| r[:counts].each { |k, v| totals[k] += v } }

  puts
  puts "Untranslated constructs across the corpus (fix from the top):"
  totals.sort_by { |_, v| -v }.first(20).each do |marker, n|
    puts format("  %-30s %d", marker, n)
  end
end
