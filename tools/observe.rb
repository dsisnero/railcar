#!/usr/bin/env ruby
# frozen_string_literal: true

# Observe real argument types by running code, and record what a method actually
# receives. This is the type oracle for parameters that Ruby leaves untyped:
#
#   def initialize(options)      # no type anywhere in the source
#     options.fetch :value
#
# Static inference cannot resolve that, because the type lives at the call
# sites. This asks the only thing that knows: the running program.
#
# Why this exists rather than an existing tool:
#
#   rbs prototype rb       static, from the AST -- every type is `untyped`
#   rbs prototype runtime  loads the code, but only introspects arity, and is
#                          deprecated; still every type is `untyped`
#   srb tc --suggest-typed static; Tapioca loads the app but only to enumerate
#                          constants and methods, never argument types
#   typeprof               the only tool designed for call-site inference, but
#                          it is static (abstract interpretation), and 0.31.1
#                          is inert on Ruby 4.0 -- it emits zero bytes
#
# Nothing standard collects argument types at runtime. TracePoint does, because
# it hands you the callee's parameter names plus a binding holding the values.
# This is the same approach MonkeyType takes for Python.
#
# Static type sources that already exist in a project (RBS, inline RBS
# comments, Sorbet signatures, Tapioca RBIs/YARD) can be collected into the
# same observations/annotations JSON shapes with tools/type_hints.rb.
#
# Caveats worth stating plainly:
#   - Only observed call sites are covered. An untested branch yields no type.
#   - Observations are whatever the driver exercised, not the full domain.
#   - It is a complement to static inference, not a replacement: use it for
#     parameters and returns that static analysis cannot resolve.
#
# Usage:
#   ruby tools/observe.rb --prefix Terminal --driver driver.rb
#   ruby tools/observe.rb --prefix Terminal --driver driver.rb --out obs.json
#
# `--driver` is any Ruby file that exercises the library; typically a gem's
# test suite entry point, or a script calling its public API.

require "json"
require "optparse"

OPTIONS = { prefix: nil, driver: nil, out: nil, depth: 2 }

OptionParser.new do |o|
  o.banner = "usage: ruby tools/observe.rb --driver FILE [options]"
  o.on("--prefix STR", "only observe classes whose name starts with STR") { |v| OPTIONS[:prefix] = v }
  o.on("--driver FILE", "Ruby file that exercises the library") { |v| OPTIONS[:driver] = v }
  o.on("--out FILE", "write JSON here (default: stdout)") { |v| OPTIONS[:out] = v }
  o.on("--depth N", Integer, "container nesting to describe (default 2)") { |v| OPTIONS[:depth] = v }
  o.on("-h", "--help") { puts o; exit 0 }
end.parse!

abort "no --driver given" unless OPTIONS[:driver]
abort "driver not found: #{OPTIONS[:driver]}" unless File.exist?(OPTIONS[:driver])

# Describe a value as a type: a class name, plus the shape of any container.
#
# Named observe_type, not describe, on purpose: this script runs *inside* the
# test framework it is instrumenting, and RSpec installs a top-level `describe`
# that silently shadowed the original version of this helper.
def observe_type(value, depth)
  # Record nil rather than dropping it. A parameter/return that really receives
  # nil must include Nil in its inferred union, or Crystal rejects the call or
  # narrows the type to a non-nil value that raises on nil at runtime.
  return "Nil" if value.nil?

  case value
  when Hash
    return "Hash" if depth <= 0 || value.empty?
    {
      "class"  => "Hash",
      "keys"   => normalize_members(value.keys.map { |k| observe_type(k, depth - 1) }.compact),
      "values" => normalize_members(value.values.map { |v| observe_type(v, depth - 1) }.compact),
    }
  when Array
    return "Array" if depth <= 0 || value.empty?
    {
      "class"    => "Array",
      "elements" => normalize_members(value.map { |v| observe_type(v, depth - 1) }.compact),
    }
  when Range
    return "Range" if depth <= 0
    {
      "class" => "Range",
      "begin" => observe_type(value.begin, depth - 1),
      "end"   => observe_type(value.end, depth - 1),
    }
  else
    if defined?(Set) && value.is_a?(Set)
      return "Set" if depth <= 0 || value.empty?
      return {
        "class"    => "Set",
        "elements" => normalize_members(value.to_a.map { |v| observe_type(v, depth - 1) }.compact),
      }
    end
    name = value.class.name
    return nil unless name
    return name if OPTIONS[:prefix].nil? ||
                   name.start_with?(OPTIONS[:prefix]) ||
                   KEEP_TYPES.include?(name)
    # A class from the test suite (e.g. a fixture drop) is not part of the
    # gem's API and will not exist in the translated program, so recording it
    # in a parameter or return type would poison the signature.
    nil
  end
end

# Core/stdlib classes that are valid in a gem's observed signatures alongside
# classes under the observation prefix.
KEEP_TYPES = %w[
  Array Hash String Symbol Integer Float NilClass TrueClass FalseClass
  Proc Method UnboundMethod Range Regexp MatchData Enumerator Set Time Date
  DateTime StringScanner BigDecimal Rational Complex
  StandardError Exception Encoding IO File Dir Struct Thread Fiber
].freeze

# Merge two descriptions so repeated observations become a union.
# Flatten a descriptor to a list. `Array(hash)` would turn the hash into
# key/value pairs, so never use it here.
def type_list(type)
  return [] if type.nil?
  type.is_a?(Array) ? type : [type]
end

# Merge two observations into a flat union. Unions must never nest: merging
# [A, B] with [C, D] has to yield [A, B, C, D], not [[A, B], [C, D]], or the
# output becomes an arbitrarily deep tree instead of a type.
# Crystal unions of a class and its subclasses collapse to the virtual base
# class, but an explicit union of concrete subclasses does not accept the base
# class itself. Collapse related classes to their nearest common class ancestor
# (ignoring Object/BasicObject and modules such as Kernel) so a restriction
# accepts every observed subclass, while unrelated classes stay separate.
CLASS_CACHE = {}
def constant_class(name)
  return CLASS_CACHE[name] if CLASS_CACHE.key?(name)
  lookup = name == "Nil" ? "NilClass" : name
  CLASS_CACHE[name] = begin
    lookup.split("::").reject(&:empty?).reduce(Object) { |mod, part| mod.const_get(part) }
  rescue NameError
    nil
  end
end

def common_class(classes)
  common = classes.map(&:ancestors).reduce { |a, b| a & b }
  return nil unless common
  common.find do |candidate|
    # Numeric cannot be a Crystal union member; keeping Integer and Float
    # separate lets ObservationTypes build `Int32 | Float64`.
    candidate.is_a?(Class) && !%w[Object BasicObject Numeric].include?(candidate.name)
  end
end

COLLAPSE_CACHE = {}
def collapse_class_types(types)
  return types unless types.all? { |t| t.is_a?(String) && t != "Hash" && t != "Array" }
  key = types.inspect
  return COLLAPSE_CACHE[key] if COLLAPSE_CACHE.key?(key)
  COLLAPSE_CACHE[key] = collapse_class_types_uncached(types)
end

def collapse_class_types_uncached(types)
  groups = types.map { |t| [t] }
  changed = true
  while changed
    changed = false
    i = 0
    while i < groups.size
      j = i + 1
      while j < groups.size
        names = groups[i] + groups[j]
        classes = names.map { |name| constant_class(name) }
        if classes.all? && common_class(classes.compact)
          groups[i] = names
          groups.delete_at(j)
          changed = true
        else
          j += 1
        end
      end
      i += 1
    end
  end
  groups.flat_map do |group|
    if group.size == 1
      group
    else
      classes = group.map { |name| constant_class(name) }.compact
      ancestor = common_class(classes)
      ancestor ? [ancestor.name] : group
    end
  end
end

# Merge different shapes of the same Array container into one shape whose
# element types are the union. Ruby arrays are heterogeneous, but Crystal's
# Array(T) is invariant: a union of Array(A) | Array(B) matches neither
# Array(Hash(...)) literal, and `Array(Hash(...)).as(Array(A | B))` is rejected
# outright. Collecting observed elements into one Array(A|B) gives the parameter
# restriction a single concrete type to match.
#
# Hash shapes are left as observed: the key/value union can include containers
# (Table options carry arrays, hashes and scalars), and collapsing them to a
# single Hash(K,V) loses the exact generic instance casts rely on.
def merge_container_types(values)
  arrays = values.select { |v| v.is_a?(Hash) && v["class"] == "Array" }
  bare_array = values.include?("Array")
  return values if arrays.empty? && !bare_array

  others = values.reject do |v|
    (v.is_a?(Hash) && v["class"] == "Array") || v == "Array"
  end

  merged = []
  detailed = arrays.select { |a| a["elements"] }
  if detailed.empty?
    merged << "Array"
  else
    elements = nil
    detailed.each do |array|
      array["elements"].each do |element|
        elements = elements.nil? ? element : union_types(elements, element)
      end
    end
    merged << if elements
                { "class" => "Array", "elements" => type_list(elements) }
              else
                "Array"
              end
  end

  merged + others
end

# Collapse sibling classes inside container member lists too. Crystal
# canonicalizes a union of subclasses in a generic argument to its virtual
# base, which then fails to match an explicit default literal of the original
# subclass union (e.g. Hash(String, ForloopDrop | TablerowloopDrop)).
def normalize_members(members)
  bare = members.select { |m| m == "Hash" || m == "Array" }
  plain = members.select { |m| m.is_a?(String) && m != "Hash" && m != "Array" }
  others = members.reject { |m| m.is_a?(String) }
  (collapse_class_types(plain) + others + bare).uniq.sort_by(&:to_s)
end

# Merge multiple observed Hash shapes in the same union into one descriptor.
# ObservationTypes already does this when converting to Crystal, but doing it
# here lets sibling class values from separate Hashes (e.g. two Border
# subclasses) be collapsed to their common base by normalize_members.
def normalize_type_node(node)
  case node
  when Hash
    node.each_with_object({}) { |(k, v), out| out[k] = normalize_type_node(v) }
  when Array
    items = node.map { |v| normalize_type_node(v) }
    hashes = items.select { |v| v.is_a?(Hash) && v["class"] == "Hash" }
    if hashes.size > 1
      keys = []
      values = []
      hashes.each do |h|
        keys.concat(h["keys"] || [])
        values.concat(h["values"] || [])
      end
      rest = items.reject { |v| v.is_a?(Hash) && v["class"] == "Hash" }
      merged = { "class" => "Hash", "keys" => normalize_members(keys),
                 "values" => normalize_members(values) }
      normalize_members(rest + [merged])
    else
      normalize_members(items)
    end
  else
    node
  end
end

UNION_CACHE = {}
def union_types(a, b)
  key = [a, b].inspect
  return UNION_CACHE[key] if UNION_CACHE.key?(key)
  UNION_CACHE[key] = union_types_uncached(a, b)
end

def union_types_uncached(a, b)
  seen = {}
  (type_list(a) + type_list(b)).each { |t| seen[t.to_s] = t }
  values = seen.values
  return nil if values.empty?
  return values.first if values.size == 1
  values = merge_container_types(values)
  return values.first if values.size == 1
  collapsed = normalize_members(values)
  collapsed.size == 1 ? collapsed.first : collapsed
end

# {class => {method => {params: {param => {type:, count:}}, returns: {type:, count:}}}}
observed = Hash.new do |h, k|
  h[k] = Hash.new do |h2, k2|
    h2[k2] = { params: Hash.new { |h3, k3| h3[k3] = { type: nil, count: 0 } },
               returns: { type: nil, count: 0 } }
  end
end

KINDS = %i[req opt keyreq key].freeze

# Resolve a Module/Class to its name without calling to_s/inspect. Gems can
# define singleton methods named to_s or inspect (Liquid::Utils does), which
# makes Module#to_s on the singleton class raise or return the wrong thing.
def observe_class_name(mod)
  return nil if mod.nil?
  name = mod.name
  return name if name
  if mod.respond_to?(:attached_object)
    attached = mod.attached_object
    return attached.name if attached.is_a?(Module)
  end
  nil
rescue StandardError
  nil
end

trace = TracePoint.new(:call, :return) do |tp|
  name = observe_class_name(tp.defined_class)
  next if name.nil?
  next if OPTIONS[:prefix] && !name.start_with?(OPTIONS[:prefix])

  binding = tp.binding
  next unless binding

  tp.parameters.each do |kind, param|
    next unless param && KINDS.include?(kind)
    value = begin
      binding.local_variable_get(param)
    rescue NameError
      next
    end

    slot = observed[name][tp.method_id.to_s][:params][param.to_s]
    slot[:type] = union_types(slot[:type], observe_type(value, OPTIONS[:depth]))
    slot[:count] += 1
  end
end

# Return types: needed wherever a method's result flows into an untyped
# position, e.g. `if x then something else [] end` -- the empty branch takes
# its type from the other one, which is whatever the call returns.
return_trace = TracePoint.new(:return) do |tp|
  name = observe_class_name(tp.defined_class)
  next if name.nil?
  next if OPTIONS[:prefix] && !name.start_with?(OPTIONS[:prefix])

  slot = observed[name][tp.method_id.to_s][:returns]
  slot[:type] = union_types(slot[:type], observe_type(tp.return_value, OPTIONS[:depth]))
  slot[:count] += 1
end

trace.enable
return_trace.enable
begin
  load File.expand_path(OPTIONS[:driver])
rescue SystemExit
  # A test suite exiting is still a successful observation run.
ensure
  trace.disable
  return_trace.disable
end

result = observed.each_with_object({}) do |(klass, methods), acc|
  acc[klass] = methods.each_with_object({}) do |(method, data), m|
    params = data[:params].transform_values do |v|
      { "type" => v[:type], "observations" => v[:count] }
    end
    returns = data[:returns][:count].zero? ? nil : {
      "type" => data[:returns][:type], "observations" => data[:returns][:count],
    }
    m[method] = { "params" => params, "returns" => returns }.compact
  end
end

result = normalize_type_node(result)
output = JSON.pretty_generate(result, max_nesting: false)
if path = OPTIONS[:out]
  File.write(path, output)
  warn "observed #{result.size} classes -> #{path}"
else
  puts output
end
