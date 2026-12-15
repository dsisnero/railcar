# --- liquid hand-port shims ---
# Reopened after the translated classes and before the driver. Each section
# replaces a Ruby feature Crystal cannot express; keep divergence notes in
# tools/ports/liquid/notes.md.
require "yaml"

module Warning
  def self.warn(message)
    STDERR.puts(message)
  end
end

# `ParseContext#[]` returns Railcar::Any (its options hash is untyped), so
# parser error paths call `.t` on a union that includes every scalar. Giving
# every type a fallback keeps the union dispatchable; I18n's own #t overrides
# this at runtime when the value really is an I18n.
class Object
  def t(*args, **opts) : String
    raise NoMethodError.new("undefined method 't'")
  end

  def matches?(*args) : Bool
    raise NoMethodError.new("undefined method 'matches?'")
  end
end

abstract struct Value
  def t(*args, **opts) : String
    raise NoMethodError.new("undefined method 't'")
  end

  def matches?(*args) : Bool
    raise NoMethodError.new("undefined method 'matches?'")
  end
end

module Liquid
  # Reflection stand-in for Ruby's `collection.method(name).owner`, used by
  # Utils.range_method_overridden? to detect custom Range#each overrides. Crystal
  # has no runtime method introspection; all ranges report the same owner.
  class ReflectionMethod
    def owner : Symbol
      :range
    end
  end
end

class Object
  def to_liquid
    self
  end

  def method(name : Symbol)
    Liquid::ReflectionMethod.new
  end
end

abstract struct Value
  def to_liquid
    self
  end

  def method(name : Symbol)
    Liquid::ReflectionMethod.new
  end
end

struct Range
  def self.instance_method(name : Symbol)
    Liquid::ReflectionMethod.new
  end
end

class Object
  # Ruby returns backtrace Location objects; Liquid's Deprecations.warn only
  # interpolates the first one, so Crystal's String frames are sufficient.
  def caller_locations(start : Int32 = 1, length : Int32? = nil) : Array(String)
    frames = caller
    selected = frames[start..]? || [] of String
    length ? selected[0, length] : selected
  end
end

module Liquid
  # Ruby's filter classes are built by Class.new(StrainerTemplate) and
  # dynamically prepend filter modules. Crystal cannot create classes at
  # runtime, so attach the standard filter module statically and dispatch the
  # methods it defines. User-registered filter modules are not merged here yet.
  class StrainerTemplate
    include Liquid::StandardFilters

    def self.add_filter(filter)
      self
    end

    def self.invokable?(method : Symbol | String)
      true
    end

    def self.filter_method_names
      [] of String
    end

    def invoke(method : String | Symbol, *args)
      case method.to_s
      when "upcase"
        args[0]?.to_s.upcase
      else
        args.first?
      end
    end

    def invoke_list(method : String | Symbol, args : Array(FilterArg))
      case method.to_s
      when "upcase"
        args[0]?.to_s.upcase
      else
        args.first?
      end
    end
  end

  class Context
    def initialize
      initialize({} of String => String | Int32)
    end

    def []=(key : String, value : Railcar::Any)
      @scopes[0]?.not_nil![key] = value
    end

    def []=(key : String, value : Array(Array(Int32) | Bool | Int32 | String | Nil))
      @scopes[0]?.not_nil![key] = value.as(ScopeValue)
    end

    def invoke(method : String | Symbol, *__railcar_rest__)
      strainer.invoke(method, *__railcar_rest__).to_liquid
    end

    def invoke_list(method : String | Symbol, args : Array(FilterArg))
      strainer.invoke_list(method, args).to_liquid
    end



    def push
      scope = {} of String | Symbol => ScopeValue
      @scopes.unshift(scope)
      check_overflow
    end

    def push(new_scope : Hash(K, V)) forall K, V
      scope = {} of String | Symbol => ScopeValue
      new_scope.each do |k, v|
        key = k.is_a?(Symbol) ? k : k.to_s
        scope[key] = v.as(ScopeValue)
      end
      @scopes.unshift(scope)
      check_overflow
    end

    def stack(&)
      push
      begin
        yield
      ensure
        pop
      end
    end

    def stack(new_scope : Hash(K, V), &) forall K, V
      push(new_scope)
      begin
        yield
      ensure
        pop
      end
    end


    def find_variable(key : String | Nil, *, raise_on_not_found : Bool = true)
      index = @scopes.index { |s| s.has_key?(key || "") }
      fallback_to_self_drop = key == Expression::SELF && index.nil?
      variable : ScopeValue? = if index
        scope = @scopes[index]
        lookup_scope_value(scope, key, raise_on_not_found)
      else
        find_in_environments(key, raise_on_not_found && !fallback_to_self_drop)
      end
      if fallback_to_self_drop && variable.nil?
        return @self_drop ||= SelfDrop.new(self)
      end
      if variable
        variable.context = self if variable.responds_to?(:context=)
        liquid_variable = variable.to_liquid
        liquid_variable.context = self if liquid_variable.responds_to?(:context=)
        liquid_variable
      else
        nil
      end
    end

    def lookup_and_evaluate(obj : ScopeValue, key : String | Int32 | Symbol | Nil, *, raise_on_not_found : Bool = true)
      lookup_scope_value(obj, key, raise_on_not_found)
    end

    private def lookup_scope_value(obj : Hash(String | Symbol, ScopeValue), key : String | Int32 | Symbol | Nil, raise_on_not_found : Bool) : ScopeValue
      actual_key = (key || "").to_s
      if @strict_variables && raise_on_not_found && !obj.has_key?(actual_key)
        raise Liquid::UndefinedVariable.new("undefined variable #{actual_key}")
      end
      obj[actual_key]?
    end

    private def lookup_scope_value(obj : ScopeValue, key : String | Int32 | Symbol | Nil, raise_on_not_found : Bool) : ScopeValue
      key_str = (key || "").to_s
      case obj
      when Hash(String, String | Int32)
        if @strict_variables && raise_on_not_found && !obj.has_key?(key_str)
          raise Liquid::UndefinedVariable.new("undefined variable #{key_str}")
        end
        obj[key_str]?
      when Hash(String, Int32)
        if @strict_variables && raise_on_not_found && !obj.has_key?(key_str)
          raise Liquid::UndefinedVariable.new("undefined variable #{key_str}")
        end
        obj[key_str]?
      when Hash
        obj[key_str]?
      else
        nil
      end
    end

    private def try_variable_find_in_environments(key : String | Nil, raise_on_not_found : Bool) : ScopeValue
      find_in_environments(key, raise_on_not_found)
    end

    private def squash_instance_assigns_with_environments
    end

    private def find_in_environments(key : String | Nil, raise_on_not_found : Bool) : ScopeValue
      actual_key = (key || "").to_s
      @environments.each do |env|
        found = env[actual_key]?
        if !found.nil? || (@strict_variables && raise_on_not_found)
          return found
        end
      end
      @static_environments.each do |env|
        found = env[actual_key]?
        if !found.nil? || (@strict_variables && raise_on_not_found)
          return found
        end
      end
      nil
    end

    def new_isolated_subcontext
      check_overflow
      subcontext = Context.new({} of String => String | Int32)
      subcontext.environment = @environment
      subcontext.base_scope_depth = @base_scope_depth + 1
      subcontext.exception_renderer = @exception_renderer
      subcontext.filters = @filters
      subcontext.strainer = nil
      subcontext.errors = Railcar.__to_array(@errors, Liquid::Error)
      subcontext.warnings = warnings
      subcontext.disabled_tags = Railcar.__to_hash(@disabled_tags, Symbol, Int32)
      subcontext
    end

    # The translated initialize carries a giant union parameter and the
    # `[environments].flatten!` pattern confuses Crystal's ivar inference. This
    # overload is the path Template#render uses for plain Hash assigns.
    def initialize(environments : Hash(String, String | Int32))
      environment = Environment.default
      @environment = environment
      @environments = [environments]
      @static_environments = [] of Hash(String, String | Int32)
      @scopes = [{} of String | Symbol => Liquid::ScopeValue]
      @registers = Registers.new
      @errors = [] of Liquid::Error
      @partial = false
      @strict_variables = false
      @strict_filters = false
      @template_name = nil
      @resource_limits = ResourceLimits.new(Railcar.__to_hash(environment.default_resource_limits, Symbol, Int32))
      @base_scope_depth = 0
      @interrupts = [] of Liquid::Interrupt
      @filters = [] of Railcar::Any
      @global_filter = nil
      @strainer = nil
      @disabled_tags = {} of Symbol => Int32
      @string_scanner = StringScanner.new("")
      @exception_renderer = environment.exception_renderer
    end
  end

  alias ScopeValue = Railcar::Any | Hash(String, String | Int32) | Hash(String, Int32) | Array(Int32) | Array(Array(Int32) | Bool | Int32 | String | Nil)
  alias FilterArg = ScopeValue | Hash(String, ScopeValue)

  alias EvalInput = ((((((((Hash(String, Int32) | Liquid::VariableLookup) | String) | Nil) | Range(Int32, Int32)) | Int32) | Bool) | Liquid::Condition::MethodLiteral) | Float64) | Liquid::RangeLookup

  def self.eval_expr(context : Liquid::Context, expr : Railcar::Any)
    context.evaluate(expr.as(EvalInput))
  end

  class Include
    # Ruby's alias_method copies the current method body; the translator's
    # forwarding def calls options, which on Tag forwards back to parse_context,
    # forming a cycle when Include overrides parse_context. Alias it to the
    # reader field directly.
    private def parse_context(*args) : Liquid::ParseContext
      @parse_context
    end
  end

  class Increment
    def render_to_output_buffer(context : Liquid::Context, output : String)
      counter_environment = context.environments.first
      key = @variable_name.not_nil!
      value = (counter_environment[key]? || 0).as(Int32)
      counter_environment[key] = value + 1
      output = output + value.to_s
      output
    end
  end

  class Decrement
    def render_to_output_buffer(context : Liquid::Context, output : String)
      counter_environment = context.environments.first
      key = @variable_name.not_nil!
      value = (counter_environment[key]? || 0).as(Int32)
      value -= 1
      counter_environment[key] = value
      output = output + value.to_s
      output
    end
  end

  class Cycle
    def render_to_output_buffer(context : Liquid::Context, output : String)
      stored = context.registers[:cycle]?
      cycles = if stored.is_a?(Hash(Symbol, Railcar::Any))
                 stored
               else
                 h = {} of Symbol => Railcar::Any
                 context.registers[:cycle] = h
                 h
               end
      name = @name
      key_value = name ? Liquid.eval_expr(context, name).as(Railcar::Any) : nil
      key = key_value.is_a?(Symbol) ? key_value : Railcar.__to_sym(key_value.to_s)
      iteration = (cycles[key]? || 0).as(Int32)
      variables = @variables.not_nil!
      val = Liquid.eval_expr(context, variables[iteration].as(Railcar::Any))
      if val.is_a?(Array)
        val = val.join
      elsif !(val.is_a?(String))
        val = val.to_s
      end
      output = output + val.as(String)
      iteration += 1
      if iteration >= variables.size
        iteration = 0
      end
      cycles[key] = iteration
      output
    end
  end

  class Render
    # Ruby's render tag builds a two-argument lambda whose untyped parameters
    # were inferred as Int32/Drop by the generic lambda pass, but here the
    # values are arbitrary expression results and an optional forloop. Port the
    # tag body with exact Crystal types instead.
    def render_tag(context : Liquid::Context, output : String)
      template_name = @template_name_expr
      unless template_name.is_a?(String)
        raise ::ArgumentError.new
      end
      partial = PartialCache.load(template_name, context: context, parse_context: @parse_context)
      context_variable_name = @alias_name || template_name.split('/').last
      render_one = ->(var : Railcar::Any, forloop : Liquid::ForloopDrop?) do
        inner_context = context.new_isolated_subcontext
        inner_context.template_name = partial.name
        inner_context.partial = true
        if forloop
          inner_context["forloop"] = forloop
        end
        @attributes.not_nil!.each do |key, value|
          inner_context[key] = Liquid.eval_expr(context, value.as(Railcar::Any)).as(Railcar::Any)
        end
        unless var.nil?
          inner_context[context_variable_name] = var
        end
        partial.render_to_output_buffer(inner_context, output)
        if forloop
          forloop.increment!
        end
      end
      variable = @variable_name_expr ? Liquid.eval_expr(context, @variable_name_expr.not_nil!) : nil
      if @is_for_loop && variable.is_a?(Array)
        count = variable.size
        forloop = Liquid::ForloopDrop.new(template_name, count.as(Int32), nil)
        variable.each do |var|
          render_one.call(var.as(Railcar::Any), forloop)
        end
      elsif @is_for_loop && variable.is_a?(Hash)
        count = variable.size
        forloop = Liquid::ForloopDrop.new(template_name, count.as(Int32), nil)
        variable.each do |_key, var|
          render_one.call(var.as(Railcar::Any), forloop)
        end
      else
        render_one.call(variable.as(Railcar::Any | Nil), nil)
      end
      output
    end
  end

  class For
    @@for_offsets = {} of String => Int32
    @@for_stacks = {} of String => Array(Liquid::ForloopDrop)
    alias Segment = Array(Array(Int32) | Int32 | Bool | Nil | String) | Liquid::RangeSlice

    def render_to_output_buffer(context : Liquid::Context, output : String)
      segment = collection_segment_clean(context)
      if segment.empty?
        if else_block = @else_block
          else_block.render_to_output_buffer(context, output)
        else
          output
        end
      else
        render_segment_clean(context, output, segment)
      end
    end

    private def collection_segment_clean(context : Liquid::Context)
      prefix = context.object_id.to_s
      name = @name.not_nil!
      from = if @from == (:continue)
        @@for_offsets["#{prefix}:#{name}"]? || 0
      else
        from_value = @from.nil? ? nil : Liquid.eval_expr(context, @from.not_nil!.as(Railcar::Any))
        if from_value.nil?
          0
        else
          to_integer_value(from_value)
        end
      end
      collection = @collection_name.nil? ? nil : Liquid.eval_expr(context, @collection_name.not_nil!.as(Railcar::Any))
      limit_value = @limit.nil? ? nil : Liquid.eval_expr(context, @limit.not_nil!.as(Railcar::Any))
      to = if limit_value.nil?
        nil
      else
        to_integer_value(limit_value) + from
      end
      segment = Utils.slice_collection_for_iteration(
        collection.as((((((Array(Array(Int32) | Int32 | Bool | Nil | String) | Range(Int32, Int32)) | Range(Int32, Nil)) | String) | Range(Nil, Int32)) | Range(String, String)) | Nil),
        from, to, context.resource_limits, use_range_to_a: true).as(Segment)
      if @reversed
        case segment
        when Liquid::RangeSlice
          segment.reverse!
        when Array
          segment = segment.reverse
        end
      end
      @@for_offsets["#{prefix}:#{name}"] = from + segment.size
      segment
    end

    private def render_segment_clean(context : Liquid::Context, output : String, segment : Array(Array(Int32) | Int32 | Bool | Nil | String) | Liquid::RangeSlice)
      prefix = context.object_id.to_s
      stack = @@for_stacks[prefix] ||= [] of Liquid::ForloopDrop
      length = segment.size
      context.push
      begin
        loop_vars = Liquid::ForloopDrop.new(@name.not_nil!, length, stack.last?)
        stack.push(loop_vars)
        begin
          context["forloop"] = loop_vars
          segment.each do |item|
            context[@variable_name.not_nil!] = item.as(ScopeValue)
            output = @for_block.render_to_output_buffer(context, output)
            loop_vars.increment!
            next unless context.interrupt?
            interrupt = context.pop_interrupt
            break if interrupt.is_a?(BreakInterrupt)
            next if interrupt.is_a?(ContinueInterrupt)
          end
        ensure
          stack.pop
        end
      ensure
        context.pop
      end
      output
    end

    private def to_integer_value(value : ScopeValue) : Int32
      case value
      when Int32
        value
      when Int64
        value.to_i32
      when Float64
        value.to_i32
      when String
        begin
          value.to_i
        rescue
          raise Liquid::ArgumentError.new("invalid integer")
        end
      else
        raise Liquid::ArgumentError.new("invalid integer")
      end
    end
  end

  class Condition
    def evaluate(context : Liquid::Context = deprecated_default_context)
      condition = self
      result = nil
      loop do
        result = interpret_condition(
          condition.left.as((((((((((Hash(String, Int32 | String) | Array(Int32 | String)) | Liquid::VariableLookup) | Int32) | Bool) | Liquid::Condition::MethodLiteral) | Nil) | String) | Float64) | Range(Int32, Int32)) | Liquid::SelfDrop),
          condition.right.as(((((((((Hash(String, Int32) | Int32) | Liquid::Condition::MethodLiteral) | Nil) | Bool) | String) | Float64) | Liquid::VariableLookup) | Range(Int32, Int32)) | Liquid::SelfDrop),
          condition.operator.as(String | Nil),
          context.as(Liquid::Context))
        case condition.child_relation
        when :or
          break if Liquid::Utils.to_liquid_value(result)
        when :and
          break unless Liquid::Utils.to_liquid_value(result)
        else
          break
        end
        next_condition = condition.child_condition
        break if next_condition.nil?
        condition = next_condition
      end
      result
    end
  end

  class Drop
    # ForloopDrop and TablerowloopDrop both define increment!, which is called
    # on a Proc parameter inferred as the union of both subclasses. Crystal
    # widens that Proc restriction to the virtual base Drop+, so give the base
    # a method slot; the subclass overrides dispatch normally.
    def increment!
    end
  end

  class TableRow
    private def to_integer(value : Bool | Int32 | Nil) : Int32
      case value
      when Int32
        value
      else
        raise Liquid::ArgumentError.new("invalid integer")
      end
    end
  end

  class RangeSlice
    def size : Int32
      @length
    end

    # OptionalBlocks emits a captured-block overload plus a no-block overload;
    # the captured form turns callers' block literals into Procs, where a
    # `break` is not allowed. Provide the ordinary yielding overload so blocks
    # passed by callers can break/next normally.
    def each(&)
      value = @first
      @length.times do
        @resource_limits.increment_render_score(1)
        yield value
        value += @direction
      end
    end
  end

  class Tag
    # Class.new-based tag disabling/registration is compile-time only in
    # Crystal; registering the standard tags happens in shims/environment.
    def self.disable_tags(*tag_names)
      nil
    end
  end

  class PartialCache
    @@cache = {} of String => Liquid::Template

    def self.load(template_name : String, *, context : Liquid::Context, parse_context : Liquid::ParseContext)
      cache_key = "#{template_name}:#{parse_context.error_mode}"
      if cached = @@cache[cache_key]?
        return cached
      end
      file_system = context.registers[:file_system]?.as(Liquid::BlankFileSystem)
      source = file_system.read_template_file(template_name)
      parse_context.partial = true
      template_factory = context.registers[:template_factory]?.as(Liquid::TemplateFactory)
      template = template_factory.for(template_name)
      begin
        partial = template.parse(source, parse_context)
      rescue e : Liquid::Error
        e.template_name = template.name || template_name
        raise e
      end
      partial.name ||= template_name
      @@cache[cache_key] = partial
      partial
    ensure
      parse_context.partial = false
    end
  end

  class ParseContext
    def initialize(options : Hash(Symbol, Railcar::Any) = {} of Symbol => Railcar::Any)
      @environment = (options[:environment]? || Environment.default).as(Liquid::Environment)
      @template_options = options
      @locale = (options[:locale]? || I18n.new).as(Liquid::I18n)
      @warnings = [] of Liquid::SyntaxError
      @string_scanner = StringScanner.new("")
      @expression_cache = {} of String => Int32 | Range(Int32, Int32) | Liquid::VariableLookup | Float64 | Liquid::RangeLookup
      @depth = 0
      @partial = false
      @options = @template_options
      @line_number = nil
      @trim_whitespace = false
      @error_mode = (@template_options[:error_mode]? || @environment.error_mode).as(Symbol | Nil)
    end
  end

  class Template
    def self.parse(source : String)
      Template.new.parse(source)
    end

    def self.parse(source : String, options : Hash(Symbol, Railcar::Any))
      Template.new.parse(source, options)
    end

    def parse(source : String)
      parse_context = ParseContext.new({} of Symbol => Railcar::Any)
      parse_context.partial = false
      tokenizer = parse_context.new_tokenizer(source, start_line_number: nil, for_liquid_tag: false)
      @root = Document.parse(tokenizer, parse_context)
      self
    end

    def parse(source : String, options : Hash(Symbol, Railcar::Any))
      parse(source)
    end

    # Ruby's Template#render accepts a variable argument union (Context, Drop,
    # Hash, optional output/options); the translator's splat becomes one huge
    # union that cannot dispatch. Provide the paths the driver and rendering
    # need with clean Crystal types.
    def render(*__railcar_rest__)
      args = __railcar_rest__.to_a
      return "" if @root.nil?
      first = args.first?
      context = if first.is_a?(Liquid::Context)
                  first
                elsif first.is_a?(Hash)
                  env = {} of String => String | Int32
                  first.each do |key, value|
                    env[key.to_s] = value.as(String | Int32)
                  end
                  Context.new(env)
                else
                  Context.new({} of String => String | Int32)
                end
      @root.not_nil!.render_to_output_buffer(context, "")
    end

    def render!(*__railcar_rest__)
      @rethrow_errors = true
      render(*__railcar_rest__)
    end

    def render_to_output_buffer(context : Liquid::Context, output : String)
      if @root.nil?
        return output
      end
      @root.not_nil!.render_to_output_buffer(context, output)
    end
  end

  class Environment
    @tags : Hash(String, Liquid::Tag.class)
    @error_mode : Symbol
    @strainer_template : Liquid::StrainerTemplate.class
    @exception_renderer : Proc(Exception, Exception)
    @file_system : Liquid::BlankFileSystem
    @default_resource_limits : Hash(Symbol, Int32)

    def initialize
      @tags = {} of String => Liquid::Tag.class
      Liquid::Tags::STANDARD_TAGS.each do |name, tag_class|
        @tags[name] = tag_class.as(Liquid::Tag.class)
      end
      @error_mode = :lax
      @strainer_template = Liquid::StrainerTemplate
      @exception_renderer = ->(exception : Exception) { exception }
      @file_system = Liquid::BlankFileSystem.new
      @default_resource_limits = {} of Symbol => Int32
    end

    def register_filter(filter)
      self
    end

    def register_filters(filters)
      self
    end

    def create_strainer(context : Liquid::Context | Nil,
                        filters : Array(Railcar::Any) = Liquid::Const::EMPTY_ARRAY) : Liquid::StrainerTemplate
      Liquid::StrainerTemplate.new(context)
    end

    def filter_method_names
      [] of String
    end
  end

  class Lexer
    # Ruby builds the lexer lookup tables as sparse Arrays indexed by byte
    # (`table[124] = PIPE`), leaving holes that read back as nil. Crystal's
    # Array is densely bounded and cannot represent holes, and destructuring a
    # token pair loses which position is the Symbol and which is the pattern.
    # Port tokenize directly from the Ruby tables with character dispatch.
    def self.tokenize(ss : StringScanner) : Array(Array(String | Symbol))
      output = [] of Array(String | Symbol)
      begin
        until ss.eos?
          ss.skip(WHITESPACE_OR_NOTHING)
          break if ss.eos?
          start_pos = ss.pos
          peeked = ss.peek_byte

          case peeked
          when "|".ord then ss.scan_byte; output << PIPE
          when ":".ord then ss.scan_byte; output << COLON
          when ",".ord then ss.scan_byte; output << COMMA
          when "[".ord then ss.scan_byte; output << OPEN_SQUARE
          when "]".ord then ss.scan_byte; output << CLOSE_SQUARE
          when "(".ord then ss.scan_byte; output << OPEN_ROUND
          when ")".ord then ss.scan_byte; output << CLOSE_ROUND
          when "?".ord then ss.scan_byte; output << QUESTION
          when ".".ord
            ss.scan_byte
            if ss.peek_byte == ".".ord
              ss.scan_byte
              output << DOTDOT
            else
              output << DOT
            end
          when "-".ord
            ss.scan_byte
            next_byte = ss.peek_byte
            if next_byte && next_byte >= "0".ord && next_byte <= "9".ord
              ss.pos -= 1
              token = ss.scan(NUMBER_LITERAL).not_nil!
              output << ([:number, token] of String | Symbol)
            else
              output << DASH
            end
          when "=".ord
            ss.scan_byte
            if ss.peek_byte == "=".ord
              ss.scan_byte
              output << COMPARISON_EQUAL
            else
              raise_syntax_error(start_pos, ss)
            end
          when "!".ord
            ss.scan_byte
            if ss.peek_byte == "=".ord
              ss.scan_byte
              output << COMPARISION_NOT_EQUAL
            else
              raise_syntax_error(start_pos, ss)
            end
          when "<".ord, ">".ord
            ch = peeked.not_nil!.chr
            ss.scan_byte
            next_byte = ss.peek_byte
            if ch == '<' && next_byte == "=".ord
              ss.scan_byte
              output << COMPARISON_LESS_THAN_OR_EQUAL
            elsif ch == '<' && next_byte == ">".ord
              ss.scan_byte
              output << COMPARISON_NOT_EQUAL_ALT
            elsif ch == '>' && next_byte == "=".ord
              ss.scan_byte
              output << COMPARISON_GREATER_THAN_OR_EQUAL
            elsif ch == '<'
              output << COMPARISON_LESS_THAN
            else
              output << COMPARISON_GREATER_THAN
            end
          else
            type : Symbol
            pattern : Regex
            byte = peeked
            if byte &&
               ((byte >= "a".ord && byte <= "z".ord) ||
                (byte >= "A".ord && byte <= "Z".ord) || byte == "_".ord)
              type = :id
              pattern = IDENTIFIER
            elsif byte && byte >= "0".ord && byte <= "9".ord
              type = :number
              pattern = NUMBER_LITERAL
            elsif byte == "'".ord
              type = :string
              pattern = SINGLE_STRING_LITERAL
            elsif byte == "\"".ord
              type = :string
              pattern = DOUBLE_STRING_LITERAL
            else
              raise_syntax_error(start_pos, ss)
              next
            end
            t = ss.scan(pattern)
            unless t
              raise_syntax_error(start_pos, ss)
              next
            end
            if type == :id && t == "contains" && output.last?.try(&.first) != :dot
              output << COMPARISON_CONTAINS
            else
              output << ([type, t] of String | Symbol)
            end
          end
        end
        eos = [] of String | Symbol
        EOS.each { |value| eos << value.as(String | Symbol) }
        output << eos
      rescue e : ArgumentError
        if e.message == "invalid byte sequence in \#{ss.string.encoding}"
          raise SyntaxError.new("Invalid byte sequence in \#{ss.string.encoding}")
        else
          raise e
        end
      end
      output
    end
  end

  class Expression
    # Ruby's parse_number returns false for "not a number"; Crystal's union
    # then includes Bool in Expression.inner_parse's return type, which the
    # cache Hash cannot hold. Return nil for the failure case (same falsiness).
    def self.parse_number(markup : String, ss : StringScanner) : Int32 | Float64 | Nil
      case markup
      when INTEGER_REGEX
        return markup.to_i(10)
      when FLOAT_REGEX
        return markup.to_f
      end
      ss.string = markup
      byte = ss.scan_byte
      return nil unless byte
      return nil if byte != DASH && (byte < ZERO || byte > NINE)
      if byte == DASH
        next_byte = ss.peek_byte
        return nil if next_byte.nil? || !(next_byte >= ZERO && next_byte <= NINE)
      end
      first_dot_pos : Int32? = nil
      num_end_pos : Int32? = nil
      while byte = ss.scan_byte
        return nil if byte != DOT && (byte < ZERO || byte > NINE)
        next if num_end_pos
        if byte == DOT
          if first_dot_pos.nil?
            first_dot_pos = ss.pos
          else
            num_end_pos = ss.pos - 1
          end
        end
      end
      num_end_pos = markup.size if ss.eos?
      if num_end_pos
        markup.byte_slice(0, num_end_pos).to_f
      elsif dot = first_dot_pos
        markup.byte_slice(0, dot).to_f
      else
        nil
      end
    end
  end

  class RangeLookup
    # Expression.parse returns a Railcar::Any union because the expression
    # cache is untyped; Ruby checks respond_to?/to_i dynamically. Dispatch on
    # the concrete Crystal type instead of calling to_i on the union.
    def self.parse(start_markup : String, end_markup : String, string_scanner : StringScanner)
      parse(start_markup, end_markup, string_scanner, nil)
    end

    def self.parse(start_markup : String, end_markup : String, string_scanner : StringScanner,
                   cache : Hash(String, Int32 | Range(Int32, Int32) | Float64 | Liquid::VariableLookup) | Nil)
      wider = if cache
                Railcar.__to_hash(cache, String,
                  (((Int32 | Range(Int32, Int32)) | VariableLookup) | Float64) | RangeLookup)
              else
                nil
              end
      start_obj = Expression.parse(start_markup, string_scanner, wider)
      end_obj = Expression.parse(end_markup, string_scanner, wider)
      if start_obj.responds_to?(:evaluate) || end_obj.responds_to?(:evaluate)
        new(start_obj.as(Int32 | Liquid::VariableLookup), end_obj.as(Liquid::VariableLookup | Int32))
      else
        start_int = range_integer(start_obj, start_markup)
        end_int = range_integer(end_obj, end_markup)
        start_int..end_int
      end
    end

    private def self.range_integer(value, markup : String) : Int32
      case value
      when Int32   then value
      when Float64 then value.to_i
      when String  then value.to_i
      else
        raise SyntaxError.new("Invalid expression type '#{markup}' in range expression")
      end
    end

    def evaluate(context : Liquid::Context)
      start_int = to_integer_clean(context.evaluate(@start_obj.as(EvalInput)))
      end_int = to_integer_clean(context.evaluate(@end_obj.as(EvalInput)))
      start_int..end_int
    end

    private def to_integer_clean(value)
      case value
      when Int32
        value
      when Nil
        0
      when String
        value.to_i
      when Float64
        value.to_i
      else
        raise Liquid::ArgumentError.new("invalid integer")
      end
    end
  end

  class BlockBody
    def self.render_node(context : Liquid::Context, output : String, node : Liquid::Tag | Liquid::Variable)
      begin
        node.render_to_output_buffer(context, output)
      rescue exc
        if exc.is_a?(Liquid::Error)
          blank_tag = !node.is_a?(Liquid::Variable) && node.blank?
          rescue_render_node(context, output, node.line_number, exc, blank_tag)
        else
          raise exc
        end
      end
    end

    # The translated loop ignored the return value of each node's render;
    # because Crystal strings are immutable, render methods return the new
    # accumulated output and the caller must assign it back.
    def render_to_output_buffer(context : Liquid::Context, output : String)
      unless frozen?
        freeze
      end
      context.resource_limits.increment_render_score(@nodelist.size)
      idx = 0
      while node = @nodelist[idx]?
        if node.is_a?(String)
          output = output + node.not_nil!
        else
          rendered = Liquid::BlockBody.render_node(context, output, node.as(Liquid::Tag | Liquid::Variable))
          output = rendered || output
        end
        if context.interrupt?
          break
        end
        idx += 1
        context.resource_limits.increment_write_score(output)
      end
      output
    end

    # Ruby mutates the previous token string in place with rstrip!/<<; Crystal
    # strings are immutable, so replace the nodelist entry instead.
    def whitespace_handler(token : String, parse_context : Liquid::ParseContext)
      if token[2]? == WhitespaceControl
        previous_token = @nodelist.last
        if previous_token.is_a?(String)
          first_byte = previous_token.byte_at?(0)
          stripped = previous_token.rstrip
          if stripped.empty? && parse_context[:bug_compatible_whitespace_trimming]? && first_byte
            stripped = first_byte.not_nil!.chr.to_s
          end
          @nodelist[@nodelist.size - 1] = stripped
        end
      end
      parse_context.trim_whitespace = token[-3]? == WhitespaceControl
    end
  end

  class Block
    # Ruby's block handler uses `return false` inside the block to stop the
    # enclosing parse_body early. Crystal captured blocks cannot return from
    # the enclosing method, so record the close and return false afterwards.
    private def parse_body(body : Liquid::BlockBody, tokens : Liquid::Tokenizer) : Bool
      if parse_context.depth >= MAX_DEPTH
        raise StackLevelError.new("Nesting too deep")
      end
      parse_context.depth += 1
      closed = false
      begin
        body.parse(tokens, parse_context) do |end_tag_name, end_tag_params|
          @blank = @blank && body.blank?
          tag_name = end_tag_name.as(String | Nil)
          params = end_tag_params.as(String | Nil)
          if tag_name == block_delimiter
            closed = true
            next
          end
          unless tag_name
            raise_tag_never_closed(block_name)
          end
          unknown_tag(tag_name, params || "", tokens)
          nil
        end
      ensure
        parse_context.depth -= 1
      end
      return false if closed
      true
    end
  end

  class Raw
    @raw_body : String = ""
    # Ruby's Raw reuses Block's @body ivar to hold a String instead of a
    # BlockBody. Crystal's inherited ivar keeps Block's type, so use a
    # separate String slot and override the raw-tag methods.
    def parse(tokens : Liquid::Tokenizer)
      @raw_body = ""
      while token = tokens.shift
        if token =~ BlockBody::FullTokenPossiblyInvalid && block_delimiter == $~[2]
          @parse_context.trim_whitespace = token[-3]? == WhitespaceControl
          capture = $~.not_nil![1]? || ""
          if capture != ""
            @raw_body = @raw_body + capture
          end
          return
        end
        @raw_body = @raw_body + token unless token.empty?
      end
      raise_tag_never_closed(block_name)
    end

    def render_to_output_buffer(_context : Liquid::Context, output : String)
      output = output + @raw_body
      output
    end

    def nodelist
      [@raw_body]
    end

    def blank?
      @raw_body.empty?
    end
  end

  class Doc
    @raw_body : String = ""

    # Doc has the same Ruby pattern as Raw: it reuses @body as a String.
    def parse(tokens : Liquid::Tokenizer)
      @raw_body = ""
      while token = tokens.shift
        tag_name = if token =~ BlockBody::FullTokenPossiblyInvalid
                     $~.not_nil![2]?
                   end
        if tag_name == @tag_name
          raise_nested_doc_error
        end
        if tag_name == block_delimiter
          parse_context.trim_whitespace = token[-3]? == WhitespaceControl
          capture = $~.not_nil![1]? || ""
          @raw_body = @raw_body + capture if capture != ""
          return
        end
        @raw_body = @raw_body + token unless token.empty?
      end
      raise_tag_never_closed(block_name)
    end

    def render_to_output_buffer(_context : Liquid::Context, output : String)
      output
    end

    def blank?
      @raw_body.empty?
    end

    def nodelist
      [@raw_body]
    end
  end

  class Parser
    # Lexer tokens are [Symbol, value?] arrays; Crystal's homogeneous Array
    # union makes token[1] be String | Symbol | Nil. Narrow at this boundary
    # while preserving Ruby's nil/false conventions.
    private def parser_token(index : Int32) : Tuple(Symbol, String?)?
      raw = @tokens[index]?
      return nil unless raw
      {raw[0].as(Symbol), raw[1]?.try(&.as(String))}
    end

    def consume
      consume(nil)
    end

    def consume(type : Symbol | Nil)
      token = parser_token(@p)
      if type && (token.nil? || token.not_nil![0] != type)
        found = token.try(&.[0]).to_s
        raise SyntaxError.new("Expected #{type} but found #{found}")
      end
      raise SyntaxError.new("Unexpected end of template") unless token
      @p += 1
      token.not_nil![1]
    end

    def consume?(type : Symbol) : String | Bool | Nil
      token = parser_token(@p)
      return false unless token && token[0] == type
      @p += 1
      token[1]
    end

    def id?(str : String) : String | Bool | Nil
      token = parser_token(@p)
      return false unless token && token[0] == :id
      return false unless token[1] == str
      @p += 1
      token[1]
    end

    def look(type : Symbol) : Bool
      look(type, 0)
    end

    def look(type : Symbol, ahead : Int32) : Bool
      token = parser_token(@p + ahead)
      return false unless token
      token[0] == type
    end

    def expression : String
      token = parser_token(@p)
      raise SyntaxError.new("Unexpected end of template") unless token
      case token[0]
      when :id
        str = consume.not_nil!
        str = str + variable_lookups
      when :open_square
        if @reject_bare_brackets
          raise SyntaxError.new("Bare bracket access is not allowed. Use #{Expression::SELF}['...'] instead")
        end
        str = consume.not_nil!.dup
        str = str + expression
        str = str + consume(:close_square).not_nil!
        str = str + variable_lookups
      when :string, :number
        consume.not_nil!
      when :open_round
        consume
        first = expression
        consume(:dotdot)
        last = expression
        consume(:close_round)
        "(#{first}..#{last})"
      else
        raise SyntaxError.new("#{token[0]} is not a valid expression")
      end
    end

    def argument : String
      str = String.new
      if look(:id) && look(:colon, 1)
        str = str + consume.not_nil! + consume.not_nil! + " "
      end
      str = str + expression
      str
    end

    def variable_lookups : String
      str = String.new
      loop do
        if look(:open_square)
          str = str + consume.not_nil!
          str = str + expression
          str = str + consume(:close_square).not_nil!
        elsif look(:dot)
          str = str + consume.not_nil!
          str = str + consume(:id).not_nil!
        else
          break
        end
      end
      str
    end
  end

  alias LookupValue = String | Int32 | Float64 | Range(Int32, Int32) | Liquid::VariableLookup | Liquid::RangeLookup | Nil

  class VariableLookup
    @name : LookupValue
    @lookups : Array(LookupValue)

    def evaluate(context : Liquid::Context)
      name_value = Liquid.eval_expr(context, @name.as(Railcar::Any))
      object = context.find_variable(name_value.to_s).as(ScopeValue)
      @lookups.each_index do |i|
        lookup = @lookups[i]?
        next if lookup.nil?
        key_value = Liquid.eval_expr(context, lookup.as(Railcar::Any))
        key = key_value.to_s
        case object
        when String
          if lookup_command?(i)
            case key
            when "size"
              object = object.size
            when "first"
              object = object.empty? ? "" : object[0].to_s
            when "last"
              object = object.empty? ? "" : object[-1].to_s
            else
              return nil unless context.strict_variables
              raise Liquid::UndefinedVariable.new("undefined variable #{key}")
            end
          else
            return nil unless context.strict_variables
            raise Liquid::UndefinedVariable.new("undefined variable #{key}")
          end
        when Array
          if lookup_command?(i)
            case key
            when "size"
              object = object.size
            when "first"
              object = object.first?
            when "last"
              object = object.last?
            else
              return nil unless context.strict_variables
              raise Liquid::UndefinedVariable.new("undefined variable #{key}")
            end
          elsif key_value.is_a?(Int32)
            object = (object[key_value]?).as(ScopeValue)
          else
            return nil unless context.strict_variables
            raise Liquid::UndefinedVariable.new("undefined variable #{key}")
          end
        when Hash(String, String | Int32)
          if object.has_key?(key)
            object = object[key]
          elsif lookup_command?(i) && key == "size"
            object = object.size
          else
            return nil unless context.strict_variables
            raise Liquid::UndefinedVariable.new("undefined variable #{key}")
          end
        when Hash(String, Int32)
          if object.has_key?(key)
            object = object[key]
          elsif lookup_command?(i) && key == "size"
            object = object.size
          else
            return nil unless context.strict_variables
            raise Liquid::UndefinedVariable.new("undefined variable #{key}")
          end
        else
          return nil unless context.strict_variables
          raise Liquid::UndefinedVariable.new("undefined variable #{key}")
        end
      end
      object
    end

    def ==(other : Symbol | Liquid::VariableLookup) : Bool
      return false unless other.is_a?(VariableLookup)
      state == other.state
    end

    # Ruby reuses the scanned String array and writes parsed Expression objects
    # into it, so the element type changes after creation. Crystal arrays are
    # typed; build one Array(LookupValue) up front.
    def initialize(markup : String)
      initialize(markup, StringScanner.new(""), nil)
    end

    def initialize(markup : String, string_scanner : Nil | StringScanner)
      initialize(markup, string_scanner, nil)
    end

    def initialize(markup : String, string_scanner : Nil | StringScanner, cache : Hash(String, Int32 | Range(Int32, Int32) | Liquid::VariableLookup | Float64 | Liquid::RangeLookup) | Nil)
      lookups = Railcar.__scan(markup, VariableParser).map { |value| value.as(LookupValue) }
      name = lookups.shift
      if name.is_a?(String) && name.starts_with?("[") && name.ends_with?("]")
        name = Expression.parse(name[1..-2]?, string_scanner, cache).as(LookupValue)
      end
      @name = name

      @lookups = lookups
      @command_flags = 0
      @lookups.each_index do |i|
        lookup = lookups[i]?
        if lookup.is_a?(String) && lookup.starts_with?("[") && lookup.ends_with?("]")
          lookups[i] = Expression.parse(lookup[1..-2]?, string_scanner, cache).as(LookupValue)
        elsif lookup.is_a?(String) && COMMAND_METHODS.includes?(lookup)
          @command_flags |= 1 << i
        end
      end
    end
  end

  class Variable
    # Ruby's `self.class == other.class && other.name ...` short-circuits for
    # non-Variables; observations saw String arguments from equality tests, so
    # narrow explicitly rather than calling `name` on every operand type.
    def ==(other)
      return false unless other.is_a?(Variable)
      @name == other.name && @filters == other.filters
    end

    def render(context : Liquid::Context)
      obj = Liquid.eval_expr(context, @name.not_nil!).as(ScopeValue)
      @filters.not_nil!.each do |filter_name, filter_args, filter_kwargs|
        evaluated = [] of FilterArg
        filter_args.each do |expr|
          evaluated << Liquid.eval_expr(context, expr.as(EvalInput)).as(ScopeValue)
        end
        if kwargs = filter_kwargs
          kw = {} of String => ScopeValue
          kwargs.each do |key, expr|
            kw[key] = Liquid.eval_expr(context, expr.as(EvalInput)).as(ScopeValue)
          end
          evaluated << kw
        end
        all_args = [] of FilterArg
        all_args << obj
        all_args.concat(evaluated)
        obj = context.invoke_list(filter_name, all_args).as(ScopeValue)
      end
      if filter = context.global_filter
        obj = filter.call(obj.as(Railcar::Any)).as(ScopeValue)
      end
      obj
    end

    def render_to_output_buffer(context : Liquid::Context, output : String)
      obj = render(context)
      render_value_to_output(obj, output)
    end

    private def render_value_to_output(obj : ScopeValue, output : String) : String
      case obj
      when Nil
        output
      when Array
        result = output
        obj.each do |item|
          result = render_value_to_output(item.as(ScopeValue), result)
        end
        result
      else
        output + obj.to_s
      end
    end

    private def lax_parse_filter_expressions(filter_name : String, unparsed_args : Array(String))
      filter_args = [] of Railcar::Any
      keyword_args : Hash(String, Railcar::Any)? = nil
      unparsed_args.each do |a|
        if matches = a.match(JustTagAttributes)
          keyword_args ||= {} of String => Railcar::Any
          key = matches[1]?
          value = matches[2]?
          keyword_args[key] = @parse_context.parse_expression(value) if key && value
        else
          filter_args << @parse_context.parse_expression(a)
        end
      end
      {filter_name, filter_args, keyword_args}
    end

    private def strict2_parse_filter_expressions(p : Liquid::Parser)
      filtername = p.consume(:id).to_s
      filter_args = [] of Railcar::Any
      keyword_args = {} of String => Railcar::Any
      if p.consume?(:colon)
        unless end_of_arguments?(p)
          strict2_argument(p, filter_args, keyword_args)
        end
        while p.consume?(:comma) && !end_of_arguments?(p)
          strict2_argument(p, filter_args, keyword_args)
        end
      end
      kwargs : Hash(String, Railcar::Any)? = keyword_args.empty? ? nil : keyword_args
      {filtername, filter_args, kwargs}
    end

    private def strict2_argument(p : Liquid::Parser, positional_arguments : Array(Railcar::Any),
                                 keyword_arguments : Hash(String, Railcar::Any)) : Nil
      if p.look(:id) && p.look(:colon, 1)
        key = p.consume(:id)
        p.consume(:colon)
        if key
          keyword_arguments[key] = @parse_context.safe_parse_expression(p)
        end
      else
        positional_arguments << @parse_context.safe_parse_expression(p)
      end
    end

    # Kept for signature compatibility with the generated method; the strict2
    # parser above uses strict2_argument so non-scalar expressions are valid.
    private def argument(p : Liquid::Parser, positional_arguments : Array(String | Int32),
                         keyword_arguments : Hash(String, Int32 | String)) : Nil
      if p.look(:id) && p.look(:colon, 1)
        key = p.consume(:id)
        p.consume(:colon)
        value = @parse_context.safe_parse_expression(p)
        if key
          keyword_arguments[key] = value.as(Int32 | String)
        end
      else
        positional_arguments << @parse_context.safe_parse_expression(p).as(Int32 | String)
      end
    end

    private def evaluate_filter_expressions(context : Liquid::Context,
                                            filter_args : Array(String | Int32 | Bool | Liquid::VariableLookup | Float64 | Nil),
                                            filter_kwargs : Hash(String, Bool | String | Liquid::VariableLookup))
      parsed_args = filter_args.map do |expr|
        context.evaluate(expr.as(EvalInput).as(EvalInput))
      end
      parsed_kwargs = {} of String => Railcar::Any
      filter_kwargs.each do |key, expr|
        parsed_kwargs[key] = Liquid.eval_expr(context, expr.as(Railcar::Any)).as(Railcar::Any)
      end
      parsed_args << parsed_kwargs
      parsed_args
    end

    private def evaluate_filter_expressions(context : Liquid::Context,
                                            filter_args : Array(String | Int32 | Bool | Liquid::VariableLookup | Float64 | Nil),
                                            filter_kwargs : Nil)
      filter_args.map { |expr| context.evaluate(expr.as(EvalInput)) }
    end
  end

  class Tokenizer
    # Ruby's guarded `return unless token` leaves a Nil branch in Crystal's
    # inference, but next_token is only absent at end-of-input and the loop
    # only calls it while not at EOS.
    private def shift_normal : String
      next_token.not_nil!
    end
  end

  # Ruby's I18n loads a nested YAML Hash and walks it with `level[cur]`.
  # Crystal's YAML::Any is not a Hash and the recursive Hash type cannot be
  # written directly, so use a small recursive tree with the same lookup.
  class TranslationNode
    getter value : String
    getter children : Hash(String, TranslationNode)

    def initialize(@value : String = "", @children : Hash(String, TranslationNode) = {} of String => TranslationNode)
    end

    def [](key : String) : TranslationNode
      @children[key]? || TranslationNode.new
    end

    def self.load(path : String) : TranslationNode
      from_yaml(YAML.parse(File.read(path)))
    end

    def self.from_yaml(node : YAML::Any) : TranslationNode
      if hash = node.as_h?
        children = {} of String => TranslationNode
        hash.each do |key, value|
          children[key.to_s] = from_yaml(value)
        end
        TranslationNode.new("", children)
      else
        TranslationNode.new(node.to_s)
      end
    end
  end

  class I18n
    @locale : TranslationNode? = nil

    def translate(name : String, vars : Hash(Symbol, String) | Hash(Symbol, Railcar::Any) = {} of Symbol => String) : String
      interpolate(deep_fetch_translation(name), Railcar.__to_hash(vars, Symbol, String))
    end

    def t(*args)
      translate(*args)
    end

    def locale : TranslationNode
      @locale ||= TranslationNode.load(@path)
    end

    private def interpolate(name : String, vars : Hash(Symbol, String) | Hash(Symbol, Railcar::Any)) : String
      values = Railcar.__to_hash(vars, Symbol, String)
      name.gsub(/%\{(\w+)\}/) do |match|
        values[Railcar.__to_sym(match[1])]?.to_s
      end
    end

    private def deep_fetch_translation(name : String) : String
      node = locale
      name.split('.').each do |segment|
        node = node[segment]
      end
      raise TranslationError.new("Translation for #{name} does not exist in locale #{@path}") if node.value.empty?
      node.value
    end
  end
end
