#!/usr/bin/env ruby
# frozen_string_literal: true

# Collect type hints from Ruby's type ecosystems for use when porting to
# Crystal. Railcar already consumes runtime observations from tools/observe.rb
# and static annotations from --annotations; this tool fills the same JSON
# shapes from the type information real Ruby projects already carry:
#
#   RBS files           .rbs declaration files (RBS::Parser)
#   inline RBS comments .rb files using `#:` / `# @rbs` (RBS::InlineParser)
#   Sorbet signatures   `sig { params(...).returns(...) }` in .rbi files
#   Tapioca RBIs        Tapioca's generated .rbi files, with Sorbet sigs
#                       and the YARD `@param` / `@return` comments on methods
#                       that have no sig
#
# Usage:
#   ruby tools/type_hints.rb --root path/to/repo \
#     --observations build/hints.observations.json \
#     --annotations build/hints.annotations.json
#
# Then:
#   build/railcar --emit file.rb --observations build/hints.observations.json \
#     --annotations build/hints.annotations.json
#
# The observations JSON matches tools/observe.rb's shape, with `{"crystal":
# Type}` as the type descriptor; ObservationTypes accepts that alongside the
# runtime descriptor format. Unknown/generic types are dropped rather than
# guessed, because an unannotated parameter is better than a wrong type.

require "json"
require "optparse"
require "prism"

RBS_AVAILABLE = begin
  require "rbs"
  true
rescue LoadError
  false
end

OPTIONS = { root: ".", observations: nil, annotations: nil, verbose: false }

OptionParser.new do |o|
  o.banner = "usage: ruby tools/type_hints.rb --root DIR [options]"
  o.on("--root DIR", "project root to scan (default: .)") { |v| OPTIONS[:root] = v }
  o.on("--observations FILE", "write Railcar observations JSON here") { |v| OPTIONS[:observations] = v }
  o.on("--annotations FILE", "write Railcar ivar annotations JSON here") { |v| OPTIONS[:annotations] = v }
  o.on("-v", "--verbose", "print skipped files and counts per source") { OPTIONS[:verbose] = true }
  o.on("-h", "--help", "show this help") { puts o; exit 0 }
end.parse!

ROOT = File.expand_path(OPTIONS[:root])
SKIP_DIRS = %w[.git node_modules vendor tmp test spec vscode jekyll fixtures].freeze

SCALAR_TYPES = {
  "String"     => "String",
  "Symbol"     => "Symbol",
  "Integer"    => "Int32",
  "Float"      => "Float64",
  "Boolean"    => "Bool",
  "bool"       => "Bool",
  "TrueClass"  => "Bool",
  "FalseClass" => "Bool",
  "NilClass"   => "Nil",
  "nil"        => "Nil",
  "Regexp"     => "Regex",
  "Regex"      => "Regex",
  "Time"       => "Time",
}.freeze

class Hints
  attr_reader :params, :returns, :annotations, :stats

  def initialize
    @params = Hash.new { |h, k| h[k] = Hash.new { |m, mk| m[mk] = Hash.new { |p, pk| p[pk] = [] } } }
    @returns = Hash.new { |h, k| h[k] = Hash.new { |m, mk| m[mk] = [] } }
    @annotations = Hash.new { |h, k| h[k] = {} }
    @stats = Hash.new(0)
  end

  def record_param(klass, method_name, param_name, type, source)
    return if type.nil? || type.empty? || param_name.nil? || param_name.to_s.empty?
    name = param_name.to_s.sub(/\A[*&]+/, "")
    return if name.empty?
    add_unique(@params[klass][method_name.to_s][name], type)
    @stats[:"#{source}_params"] += 1
  end

  def record_return(klass, method_name, type, source)
    return if type.nil? || type.empty?
    add_unique(@returns[klass][method_name.to_s], type)
    @stats[:"#{source}_returns"] += 1
  end

  def record_annotation(klass, ivar, type, source)
    return if type.nil? || type.empty? || klass.nil? || klass.empty?
    name = ivar.to_s.start_with?("@") ? ivar.to_s : "@#{ivar}"
    existing = @annotations[klass][name]
    if existing.nil? || existing == type
      @annotations[klass][name] = type
    else
      @annotations[klass][name] = merge_union(existing, type)
    end
    @stats[:"#{source}_annotations"] += 1
  end

  def observations_json
    result = {}
    klasses = (@params.keys + @returns.keys).uniq
    klasses.each do |klass|
      param_methods = @params.key?(klass) ? @params[klass] : {}
      return_methods = @returns.key?(klass) ? @returns[klass] : {}
      (param_methods.keys + return_methods.keys).uniq.each do |method_name|
        params = {}
        (param_methods[method_name] || {}).each do |name, types|
          next if types.empty?
          params[name] = { "type" => { "crystal" => merge_union(*types) }, "observations" => 1 }
        end
        ret_types = return_methods[method_name] || []
        next if params.empty? && ret_types.empty?
        entry = {}
        entry["params"] = params unless params.empty?
        unless ret_types.empty?
          entry["returns"] = { "type" => { "crystal" => merge_union(*ret_types) }, "observations" => 1 }
        end
        result[klass] ||= {}
        result[klass][method_name] = entry
      end
    end
    result
  end

  private

  def add_unique(list, type)
    text = type.to_s
    list << text unless list.include?(text)
  end

  def merge_union(*types)
    flat = []
    types.each do |type|
      split_union(type.to_s).each do |part|
        flat << part unless flat.include?(part)
      end
    end
    flat.join(" | ")
  end

  # Split a Crystal union on top-level " | " only, leaving nested unions inside
  # generic arguments intact.
  def split_union(text)
    parts = []
    current = +""
    depth = 0
    i = 0
    while i < text.length
      char = text[i]
      depth += 1 if char == "("
      depth -= 1 if char == ")" && depth > 0
      if depth == 0 && text[i, 3] == " | "
        parts << current.strip unless current.strip.empty?
        current = +""
        i += 3
        next
      end
      current << char
      i += 1
    end
    parts << current.strip unless current.strip.empty?
    parts
  end
end

HINTS = Hints.new

# --- RBS type conversion --------------------------------------------------

class RbsConverter
  def convert(type)
    case type
    when RBS::Types::ClassInstance
      class_instance(type)
    when RBS::Types::Union
      parts = type.types.filter_map { |t| convert(t) }.uniq
      return nil if parts.empty?
      parts.size == 1 ? parts.first : parts.join(" | ")
    when RBS::Types::Optional
      inner = convert(type.type)
      inner ? "#{inner} | Nil" : nil
    when RBS::Types::Tuple
      parts = type.types.map { |t| convert(t) }
      parts.all? ? "Tuple(#{parts.join(", ")})" : nil
    when RBS::Types::Literal
      case type.literal
      when String then "String"
      when Integer then "Int32"
      when Symbol then "Symbol"
      when true, false then "Bool"
      end
    when RBS::Types::Bases::Bool then "Bool"
    when RBS::Types::Bases::Nil then "Nil"
    when RBS::Types::Bases::Void then nil
    when RBS::Types::Bases::Any then nil
    when RBS::Types::Bases::Self, RBS::Types::Bases::Instance,
         RBS::Types::Bases::Class, RBS::Types::Bases::Top, RBS::Types::Bases::Bottom
      nil
    when RBS::Types::Interface, RBS::Types::Alias, RBS::Types::Variable,
         RBS::Types::Record, RBS::Types::Intersection, RBS::Types::Proc,
         RBS::Types::ClassSingleton
      nil
    else
      nil
    end
  end

  private

  def class_instance(type)
    name = type.name.to_s.sub(/\A::/, "")
    args = type.args.map { |arg| convert(arg) }
    case name
    when "Array"
      args.size == 1 && args[0] ? "Array(#{args[0]})" : nil
    when "Hash"
      args.size == 2 && args.all? ? "Hash(#{args[0]}, #{args[1]})" : nil
    when "Set"
      args.size == 1 && args[0] ? "Set(#{args[0]})" : nil
    when "Range", "Enumerator", "Enumerator::Lazy", "Proc"
      nil
    else
      return SCALAR_TYPES[name] if SCALAR_TYPES.key?(name)
      return nil if name == "Object" || name == "BasicObject" || name == "Numeric"
      return nil unless args.empty? # Crystal needs generic args for parameterized classes
      name.start_with?("_") ? nil : name
    end
  end
end

RBS_CONVERTER = RbsConverter.new

# --- Sorbet / Tapioca type conversion ------------------------------------

class SorbetConverter
  def convert(node)
    return nil unless node

    case node
    when Prism::ConstantReadNode, Prism::ConstantPathNode
      scalar(const_name(node))
    when Prism::CallNode
      call(node)
    when Prism::ArrayNode
      parts = node.elements.map { |e| convert(e) }
      parts.all? ? "Tuple(#{parts.join(", ")})" : nil
    else
      nil
    end
  end

  private

  def const_name(node)
    node.respond_to?(:full_name) ? node.full_name.to_s : ""
  end

  def scalar(name)
    clean = name.sub(/\A::/, "")
    return SCALAR_TYPES[clean] if SCALAR_TYPES.key?(clean)
    return "Bool" if clean == "T::Boolean"
    return nil if clean.start_with?("T::")
    return nil if clean == "Object" || clean == "BasicObject" || clean == "Numeric"
    clean
  end

  def call(node)
    name = node.name
    args = node.arguments&.arguments || []
    receiver = node.receiver

    case name
    when :nilable
      inner = convert(args[0] || receiver)
      inner ? "#{inner} | Nil" : nil
    when :any
      parts = args.filter_map { |a| convert(a) }.uniq
      parts.empty? ? nil : parts.join(" | ")
    when :all
      nil
    when :let, :cast
      convert(args.last)
    when :[]
      receiver_name = receiver ? const_name(receiver).sub(/\A::/, "") : ""
      mapped = args.filter_map { |a| convert(a) }
      case receiver_name
      when "T::Array", "Array"
        mapped.size == 1 ? "Array(#{mapped[0]})" : nil
      when "T::Hash", "Hash"
        mapped.size == 2 ? "Hash(#{mapped[0]}, #{mapped[1]})" : nil
      when "T::Set", "Set"
        mapped.size == 1 ? "Set(#{mapped[0]})" : nil
      else
        nil
      end
    else
      nil
    end
  end
end

SORBET_CONVERTER = SorbetConverter.new

# --- YARD comment type conversion ----------------------------------------

class YardConverter
  def convert(text)
    source = text.to_s.strip
    return nil if source.empty?

    # A trailing ? is YARD's nullable shorthand.
    nullable = source.end_with?("?")
    source = source[0...-1].strip if nullable
    type = parse(source)
    return nil unless type
    nullable ? "#{type} | Nil" : type
  end

  private

  def parse(source)
    parts = split_top_level(source, ["|", ","])
    if parts.size > 1
      mapped = parts.filter_map { |p| parse(p.strip) }.uniq
      return mapped.empty? ? nil : mapped.join(" | ")
    end

    # `<...>` and `(...)` generic notation, e.g. Array<String> or Hash(K, V).
    if (match = source.match(/\A([A-Za-z_][\w:]*)\s*<(.+)>\z/))
      return generic(match[1], match[2])
    end
    if (match = source.match(/\A([A-Za-z_][\w:]*)\s*\((.+)\)\z/))
      return generic(match[1], match[2])
    end
    if (match = source.match(/\AHash\s*\{(.+)\}\z/))
      return hash_from(match[1])
    end

    clean = source.sub(/\A::/, "")
    return SCALAR_TYPES[clean] if SCALAR_TYPES.key?(clean)
    return nil if %w[Object BasicObject Numeric void self untyped Array Hash Proc Range].include?(clean)
    clean
  end

  def generic(name, args_text)
    args = split_top_level(args_text, [","]).map { |a| parse(a.strip) }
    case name
    when "Array"
      args.size == 1 && args[0] ? "Array(#{args[0]})" : nil
    when "Hash"
      args.size == 2 && args.all? ? "Hash(#{args[0]}, #{args[1]})" : nil
    when "Set"
      args.size == 1 && args[0] ? "Set(#{args[0]})" : nil
    else
      nil
    end
  end

  def hash_from(text)
    key, value = text.split("=>", 2)
    return nil unless value
    k = parse(key.strip)
    v = parse(value.strip)
    k && v ? "Hash(#{k}, #{v})" : nil
  end

  def split_top_level(text, separators)
    parts = []
    current = +""
    depth = 0
    i = 0
    while i < text.length
      char = text[i]
      if "<({[".include?(char)
        depth += 1
      elsif ">)}]".include?(char)
        depth -= 1 if depth > 0
      end

      if depth == 0
        matched = separators.find { |sep| text[i, sep.length] == sep }
        if matched
          parts << current
          current = +""
          i += matched.length
          next
        end
      end
      current << char
      i += 1
    end
    parts << current
    parts.reject(&:empty?)
  end
end

YARD_CONVERTER = YardConverter.new

# --- shared helpers -------------------------------------------------------

def join_scope(scope, name)
  raw = name.to_s
  absolute = raw.start_with?("::")
  clean = raw.sub(/\A::/, "")
  return clean if absolute
  (scope + clean.split("::")).join("::")
end

def prism_constant_name(node)
  return nil unless node
  case node
  when Prism::ConstantReadNode then node.name.to_s
  when Prism::ConstantPathNode then node.full_name.to_s.sub(/\A::/, "")
  end
end

def prism_def_params(node)
  params = { req: [], opt: [], rest: nil, post: [], keywords: [] }
  return params unless node.respond_to?(:parameters) && node.parameters

  p = node.parameters
  return params unless p.is_a?(Prism::ParametersNode)

  params[:req] = p.requireds.map { |x| x.name.to_s if x.respond_to?(:name) }.compact
  params[:opt] = p.optionals.map { |x| x.name.to_s if x.respond_to?(:name) }.compact
  params[:post] = p.posts.map { |x| x.name.to_s if x.respond_to?(:name) }.compact
  if p.rest.is_a?(Prism::RestParameterNode) && p.rest.name
    params[:rest] = p.rest.name.to_s
  end
  p.keywords.each do |kw|
    next unless kw.is_a?(Prism::RequiredKeywordParameterNode) || kw.is_a?(Prism::OptionalKeywordParameterNode)
    params[:keywords] << kw.name.to_s if kw.name
  end
  params
end

def rbs_function_params(function, ruby_params = nil)
  result = []
  ruby_params ||= { req: [], opt: [], post: [] }

  name_of = lambda do |param|
    name = param.respond_to?(:name) ? param.name : nil
    name&.to_s
  end

  function.required_positionals.each_with_index do |param, index|
    name = name_of.call(param) || ruby_params[:req][index]
    result << [name, param.type] if name
  end

  function.optional_positionals.each_with_index do |param, index|
    name = name_of.call(param) || ruby_params[:opt][index]
    result << [name, param.type] if name
  end

  if function.respond_to?(:trailing_positionals)
    function.trailing_positionals.each_with_index do |param, index|
      name = name_of.call(param) || ruby_params[:post][index]
      result << [name, param.type] if name
    end
  end

  if function.respond_to?(:required_keywords)
    function.required_keywords.each do |keyword, param|
      name = name_of.call(param) || keyword.to_s
      result << [name, param.type] if name
    end
  end

  if function.respond_to?(:optional_keywords)
    function.optional_keywords.each do |keyword, param|
      name = name_of.call(param) || keyword.to_s
      result << [name, param.type] if name
    end
  end

  result
end

def record_rbs_function(klass, method_name, function, ruby_params, source)
  rbs_function_params(function, ruby_params).each do |name, type|
    converted = RBS_CONVERTER.convert(type)
    HINTS.record_param(klass, method_name, name, converted, source) if converted
  end
  if (ret = RBS_CONVERTER.convert(function.return_type))
    HINTS.record_return(klass, method_name, ret, source)
  end
end

# --- inline RBS in .rb files ----------------------------------------------

def process_inline_member(member, klass)
  case member
  when RBS::AST::Ruby::Members::DefMember
    method_name = member.name.to_s
    ruby_params = prism_def_params(member.node)
    member.method_type.overloads.each do |overload|
      method_type = overload.method_type
      next unless method_type.type.is_a?(RBS::Types::Function)
      record_rbs_function(klass, method_name, method_type.type, ruby_params, :inline_rbs)
    end
  when RBS::AST::Ruby::Members::AttributeMember
    type = member.respond_to?(:type) ? member.type : nil
    return unless type && (crystal = RBS_CONVERTER.convert(type))
    member.names.each do |name|
      attr = name.to_s
      if member.is_a?(RBS::AST::Ruby::Members::AttrReaderMember) ||
         member.is_a?(RBS::AST::Ruby::Members::AttrAccessorMember)
        HINTS.record_return(klass, attr, crystal, :inline_rbs)
      end
      if member.is_a?(RBS::AST::Ruby::Members::AttrWriterMember) ||
         member.is_a?(RBS::AST::Ruby::Members::AttrAccessorMember)
        HINTS.record_param(klass, "#{attr}=", attr, crystal, :inline_rbs)
      end
      HINTS.record_annotation(klass, "@#{attr}", crystal, :inline_rbs)
    end
  when RBS::AST::Ruby::Members::InstanceVariableMember
    if (crystal = RBS_CONVERTER.convert(member.type))
      HINTS.record_annotation(klass, member.name.to_s.sub(/\A@/, ""), crystal, :inline_rbs)
    end
  end
end

def walk_inline_declarations(declarations, scope = [])
  declarations.each do |decl|
    case decl
    when RBS::AST::Ruby::Declarations::ClassDecl
      klass = join_scope(scope, decl.class_name.to_s)
      decl.members.each { |m| process_inline_member(m, klass) unless m.is_a?(RBS::AST::Ruby::Declarations::Base) }
      nested = decl.members.select { |m| m.is_a?(RBS::AST::Ruby::Declarations::Base) }
      walk_inline_declarations(nested, klass.split("::"))
    when RBS::AST::Ruby::Declarations::ModuleDecl
      klass = join_scope(scope, decl.module_name.to_s)
      decl.members.each { |m| process_inline_member(m, klass) unless m.is_a?(RBS::AST::Ruby::Declarations::Base) }
      nested = decl.members.select { |m| m.is_a?(RBS::AST::Ruby::Declarations::Base) }
      walk_inline_declarations(nested, klass.split("::"))
    end
  end
end

def scan_inline_rbs(path)
  return unless defined?(RBS::InlineParser)

  source = File.read(path)
  prism_result = Prism.parse(source)
  buffer = RBS::Buffer.new(name: path, content: source)
  result = RBS::InlineParser.parse(buffer, prism_result)
  walk_inline_declarations(result.declarations)
  HINTS.stats[:inline_rbs_files] += 1
rescue StandardError => e
  HINTS.stats[:inline_rbs_errors] += 1
  warn "inline RBS skipped #{path}: #{e.message}" if OPTIONS[:verbose]
end

# --- .rbs files -----------------------------------------------------------

def process_rbs_member(member, klass)
  case member
  when RBS::AST::Members::MethodDefinition
    method_name = member.name.to_s
    member.overloads.each do |overload|
      method_type = overload.method_type
      next unless method_type.type.is_a?(RBS::Types::Function)
      record_rbs_function(klass, method_name, method_type.type, nil, :rbs)
    end
  when RBS::AST::Members::AttrReader, RBS::AST::Members::AttrAccessor,
       RBS::AST::Members::AttrWriter
    crystal = RBS_CONVERTER.convert(member.type)
    return unless crystal
    attr = member.name.to_s
    unless member.is_a?(RBS::AST::Members::AttrWriter)
      HINTS.record_return(klass, attr, crystal, :rbs)
    end
    unless member.is_a?(RBS::AST::Members::AttrReader)
      HINTS.record_param(klass, "#{attr}=", attr, crystal, :rbs)
    end
    HINTS.record_annotation(klass, "@#{attr}", crystal, :rbs)
  when RBS::AST::Members::InstanceVariable
    if (crystal = RBS_CONVERTER.convert(member.type))
      HINTS.record_annotation(klass, member.name.to_s.sub(/\A@/, ""), crystal, :rbs)
    end
  end
end

def walk_rbs_declarations(declarations, scope = [])
  declarations.each do |decl|
    case decl
    when RBS::AST::Declarations::Class, RBS::AST::Declarations::Module
      klass = join_scope(scope, decl.name.to_s)
      decl.members.each { |m| process_rbs_member(m, klass) }
      nested = decl.members.select do |m|
        m.is_a?(RBS::AST::Declarations::Class) || m.is_a?(RBS::AST::Declarations::Module)
      end
      walk_rbs_declarations(nested, klass.split("::"))
    end
  end
end

def scan_rbs_file(path)
  source = File.read(path)
  _buffer, _directives, declarations = RBS::Parser.parse_signature(source)
  walk_rbs_declarations(declarations)
  HINTS.stats[:rbs_files] += 1
rescue StandardError => e
  HINTS.stats[:rbs_errors] += 1
  warn "RBS skipped #{path}: #{e.message}" if OPTIONS[:verbose]
end

# --- Sorbet RBIs and Tapioca YARD comments --------------------------------

def parse_sorbet_sig(node)
  block = node.block
  return nil unless block.is_a?(Prism::BlockNode)

  body = block.body
  expression = body.is_a?(Prism::StatementsNode) ? body.body.last : body
  params = {}
  returns = nil

  current = expression
  while current.is_a?(Prism::CallNode)
    case current.name
    when :params
      args = current.arguments&.arguments || []
      hash = args.first
      if hash.is_a?(Prism::KeywordHashNode) || hash.is_a?(Prism::HashNode)
        hash.elements.each do |assoc|
          next unless assoc.is_a?(Prism::AssocNode)
          key = assoc.key
          name = if key.is_a?(Prism::SymbolNode) || key.is_a?(Prism::StringNode)
                   key.unescaped
                 end
          next unless name
          type = SORBET_CONVERTER.convert(assoc.value)
          params[name.to_s] = type if type
        end
      end
    when :returns
      arg = current.arguments&.arguments&.first
      returns = SORBET_CONVERTER.convert(arg) if arg
    end
    current = current.receiver
  end

  { params: params, returns: returns }
end

def leading_comment_lines(lines, start_line)
  comments = []
  index = start_line - 2
  while index >= 0 && lines[index] =~ /^\s*#/
    comments.unshift(lines[index])
    index -= 1
  end
  comments
end

def parse_yard_comments(comments)
  params = {}
  returns = nil
  comments.each do |line|
    text = line.sub(/^\s*#\s?/, "")
    if (match = text.match(/^@param\s+([*&]*\w+)\s+\[(.+)\]\s*(.*)$/))
      name = match[1].sub(/\A[*&]+/, "")
      type = YARD_CONVERTER.convert(match[2])
      params[name] = type if type
    elsif (match = text.match(/^@param\s+\[(.+)\]\s+([*&]*\w+)\s*(.*)$/))
      name = match[2].sub(/\A[*&]+/, "")
      type = YARD_CONVERTER.convert(match[1])
      params[name] = type if type
    elsif (match = text.match(/^@return\s+\[(.+)\]\s*(.*)$/))
      type = YARD_CONVERTER.convert(match[1])
      returns = type if type
    end
  end
  { params: params, returns: returns }
end

def process_rbi_def(node, klass, sig, lines)
  method_name = node.name.to_s
  yard = parse_yard_comments(leading_comment_lines(lines, node.location.start_line))
  params = yard[:params].dup
  params.merge!(sig[:params]) if sig
  returns = sig && sig[:returns] ? sig[:returns] : yard[:returns]

  params.each do |name, type|
    source = sig && sig[:params].key?(name) ? :sorbet : :yard
    HINTS.record_param(klass, method_name, name, type, source)
  end
  if returns
    source = sig && sig[:returns] ? :sorbet : :yard
    HINTS.record_return(klass, method_name, returns, source)
  end
end

def process_rbi_attr(node, klass, sig, lines)
  args = node.arguments&.arguments || []
  names = args.filter_map { |a| a.unescaped if a.is_a?(Prism::SymbolNode) }
  return if names.empty?

  yard = parse_yard_comments(leading_comment_lines(lines, node.location.start_line))
  type = sig && sig[:returns] ? sig[:returns] : yard[:returns]
  return unless type

  names.each do |name|
    if node.name == :attr_reader || node.name == :attr_accessor
      HINTS.record_return(klass, name, type, sig ? :sorbet : :yard)
    end
    if node.name == :attr_writer || node.name == :attr_accessor
      HINTS.record_param(klass, "#{name}=", name, type, sig ? :sorbet : :yard)
    end
    HINTS.record_annotation(klass, "@#{name}", type, sig ? :sorbet : :yard)
  end
end

def walk_rbi_statements(node, scope, lines)
  return unless node
  if node.is_a?(Prism::ProgramNode)
    return walk_rbi_statements(node.statements, scope, lines)
  end
  statements = node.is_a?(Prism::StatementsNode) ? node.body : [node].compact
  pending_sig = nil

  statements.each do |statement|
    case statement
    when Prism::CallNode
      if statement.name == :sig && statement.block.is_a?(Prism::BlockNode)
        pending_sig = parse_sorbet_sig(statement)
        next
      end
      if statement.receiver.nil? && %i[attr_reader attr_writer attr_accessor].include?(statement.name)
        process_rbi_attr(statement, scope.join("::"), pending_sig, lines)
        pending_sig = nil
        next
      end
      pending_sig = nil
    when Prism::DefNode
      process_rbi_def(statement, scope.join("::"), pending_sig, lines)
      pending_sig = nil
    when Prism::ClassNode, Prism::ModuleNode
      name = prism_constant_name(statement.constant_path)
      if name
        qualified = join_scope(scope, name)
        walk_rbi_statements(statement.body, qualified.split("::"), lines)
      end
      pending_sig = nil
    when Prism::SingletonClassNode
      walk_rbi_statements(statement.body, scope, lines)
      pending_sig = nil
    else
      pending_sig = nil
    end
  end
end

def scan_rbi_file(path)
  source = File.read(path)
  result = Prism.parse(source)
  walk_rbi_statements(result.value, [], source.lines)
  HINTS.stats[:rbi_files] += 1
rescue StandardError => e
  HINTS.stats[:rbi_errors] += 1
  warn "RBI skipped #{path}: #{e.message}" if OPTIONS[:verbose]
end

# --- scan -----------------------------------------------------------------

def collect_files(root, suffix)
  Dir.glob(File.join(root, "**", "*#{suffix}")).reject do |path|
    relative = path.sub("#{root}/", "")
    relative.split("/").any? { |part| SKIP_DIRS.include?(part) }
  end.sort
end

def write_json(path, object)
  dir = File.dirname(path)
  Dir.mkdir_p(dir) unless Dir.exist?(dir)
  File.write(path, JSON.pretty_generate(object, max_nesting: false))
end

def scan_leading_annotations_in_ruby(root)
  # Sorbet's #: inline comments also annotate attrs with a leading line:
  #   #: Encoding
  #   attr_accessor :encoding
  # RBS::InlineParser only reads trailing attribute annotations, so pick up
  # the leading form here with Prism and source lines.
  collect_files(root, ".rb").each do |path|
    source = File.read(path)
    result = Prism.parse(source)
    lines = source.lines
    walk = lambda do |node, scope|
      return unless node
      node = node.statements if node.is_a?(Prism::ProgramNode)
      statements = node.is_a?(Prism::StatementsNode) ? node.body : [node].compact
      statements.each do |statement|
        case statement
        when Prism::ClassNode, Prism::ModuleNode
          name = prism_constant_name(statement.constant_path)
          next unless name
          qualified = join_scope(scope, name)
          walk.call(statement.body, qualified.split("::"))
        when Prism::CallNode
          next unless statement.receiver.nil? && %i[attr_reader attr_writer attr_accessor].include?(statement.name)
          line_index = statement.location.start_line - 2
          next if line_index < 0
          comment = lines[line_index]
          match = comment&.match(/^\s*#:\s*(.+)$/)
          next unless match
          type = begin
            RBS_CONVERTER.convert(RBS::Parser.parse_type(match[1].strip))
          rescue StandardError
            nil
          end
          next unless type
          statement.arguments&.arguments&.each do |arg|
            next unless arg.is_a?(Prism::SymbolNode)
            attr = arg.unescaped
            HINTS.record_annotation(scope.join("::"), "@#{attr}", type, :inline_rbs)
            if statement.name == :attr_reader || statement.name == :attr_accessor
              HINTS.record_return(scope.join("::"), attr, type, :inline_rbs)
            end
            if statement.name == :attr_writer || statement.name == :attr_accessor
              HINTS.record_param(scope.join("::"), "#{attr}=", attr, type, :inline_rbs)
            end
          end
        end
      end
    end
    walk.call(result.value, [])
  rescue StandardError => e
    warn "inline attr scan skipped #{path}: #{e.message}" if OPTIONS[:verbose]
  end
end

# RBS files and inline RBS only when the rbs gem is present.
if RBS_AVAILABLE
  collect_files(ROOT, ".rbs").each { |path| scan_rbs_file(path) }
  collect_files(ROOT, ".rb").each { |path| scan_inline_rbs(path) }
  scan_leading_annotations_in_ruby(ROOT)
else
  warn "rbs gem not installed: skipping RBS and inline-RBS sources"
end

# Sorbet signatures and Tapioca RBIs.
collect_files(ROOT, ".rbi").each { |path| scan_rbi_file(path) }

observations = HINTS.observations_json
annotations = HINTS.annotations

if path = OPTIONS[:observations]
  write_json(path, observations)
else
  puts JSON.pretty_generate(observations, max_nesting: false)
end

write_json(OPTIONS[:annotations], annotations) if OPTIONS[:annotations]

if OPTIONS[:verbose] || OPTIONS[:annotations] || OPTIONS[:observations]
  warn "type hints from #{ROOT}:"
  warn "  classes=#{observations.size} methods=#{observations.values.sum(&:size)} annotations=#{annotations.values.sum(&:size)}"
  HINTS.stats.sort_by { |k, _| k.to_s }.each do |key, value|
    warn "  #{key}=#{value}"
  end
end
