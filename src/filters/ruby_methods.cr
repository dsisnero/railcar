# Filter: Ruby core-API method names that Crystal spells differently.
#
# This is the Crystal arm of what used to be the table-driven MethodMap. It is
# deliberately not a general Ruby-stdlib compatibility layer: Crystal's stdlib
# already covers a large share of Ruby's core API under the same names. This
# table exists only for the places where the *name* differs but the semantics
# line up, so the emitted code stays idiomatic and needs no runtime shim.
#
# Add a row when the conformance harness reports a compile error of the form
# "undefined method 'x' for <core type>". Methods where Crystal's same-named
# method has *different semantics* do not belong here -- those need a shim, or
# a lowering pass, and must be recorded as a known divergence.
#
#   .length  → .size
#
# Semantics check: Crystal's String#size counts characters, exactly like
# Ruby's String#length (verified for ASCII, Latin-1, CJK and emoji in
# conformance/cases/240_string_length_multibyte.rb). Array#size is likewise
# the element count. So this rename is exact, not an approximation -- but it
# stays pinned by that case so any future drift shows up.

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"

module Railcar
  class RubyMethods < Crystal::Transformer
    @defined_methods = Set(String).new
    @scanned = false
    @constant_nodes = {} of String => Crystal::ASTNode
    @constant_capture_cache = {} of String => Bool
    @constant_captures = {} of String => Bool
    @@scan_temp : Int32 = 0

    class ConstantCollector < Crystal::Visitor
      getter nodes = {} of String => Crystal::ASTNode

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Assign)
        target = node.target
        if target.is_a?(Crystal::Path)
          path = target.as(Crystal::Path)
          full = path.names.join("::")
          @nodes[full] = node.value
          @nodes[path.names.last] = node.value unless @nodes.has_key?(path.names.last)
        end
        true
      end
    end

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      unless @scanned
        @scanned = true
        finder = DefFinder.new
        node.accept(finder)
        @defined_methods = finder.names
        collector = ConstantCollector.new
        node.accept(collector)
        @constant_nodes = collector.nodes
        @constant_capture_cache.clear
        @constant_captures.clear
      end
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    # Avoid rewriting `.scan(CONSTANT_REGEX)` to the full-match helper when
    # the regex has capturing groups (Ruby then yields arrays of captures).
    # Resolve constant regex/string definitions conservatively; unknown or
    # interpolated-unresolvable sources count as capturing.
    private def constant_no_captures?(name : String) : Bool
      if found = @constant_captures[name]?
        return found
      end
      if cached = @constant_capture_cache[name]?
        return cached
      end
      @constant_capture_cache[name] = true
      value = @constant_nodes[name]?
      result = value ? !expression_captures?(value) : false
      @constant_capture_cache[name] = result
      @constant_captures[name] = result
      result
    end

    private def expression_captures?(node : Crystal::ASTNode) : Bool
      case node
      when Crystal::RegexLiteral
        source = node.as(Crystal::RegexLiteral).value
        source.is_a?(Crystal::StringLiteral) && has_capturing_group?(source.as(Crystal::StringLiteral).value)
      when Crystal::StringLiteral
        has_capturing_group?(node.as(Crystal::StringLiteral).value)
      when Crystal::StringInterpolation
        node.as(Crystal::StringInterpolation).expressions.any? do |part|
          case part
          when Crystal::StringLiteral
            has_capturing_group?(part.as(Crystal::StringLiteral).value)
          when Crystal::Path
            name = part.as(Crystal::Path).names.join("::")
            last = part.as(Crystal::Path).names.last
            !(constant_no_captures?(name) || constant_no_captures?(last))
          else
            true
          end
        end
      when Crystal::Path
        name = node.as(Crystal::Path).names.join("::")
        last = node.as(Crystal::Path).names.last
        !(constant_no_captures?(name) || constant_no_captures?(last))
      when Crystal::Call
        call = node.as(Crystal::Call)
        if call.name == "new" && call.obj.is_a?(Crystal::Path) &&
           call.obj.as(Crystal::Path).names.last == "Regex" && call.args.size == 1
          expression_captures?(call.args[0])
        else
          true
        end
      else
        true
      end
    end

    private def has_capturing_group?(source : String) : Bool
      index = 0
      while index < source.size
        char = source[index]
        if char == '\\'
          index += 2
          next
        end
        if char == '('
          if index + 1 >= source.size || source[index + 1] != '?'
            return true
          end
          # `(?:`, `(?=`, `(?!`, `(?>`, `(?#`, `(?<=`, `(?<!` are non-capturing;
          # `(?<name>` and `(?P<name>` are named captures.
          rest = source[(index + 2)..]
          unless rest.starts_with?(":") || rest.starts_with?("=") || rest.starts_with?("!") ||
                 rest.starts_with?(">") || rest.starts_with?("#") ||
                 rest.starts_with?("<=") || rest.starts_with?("<!")
            # Inline option groups like `(?i:...)` are non-capturing; a bare
            # `(?i)` toggles flags; other `(?...)` forms are captures.
            if rest.starts_with?("i") || rest.starts_with?("m") || rest.starts_with?("x")
              colon = rest.index(':')
              close = rest.index(')')
              if colon && (close.nil? || colon < close)
                # skip to colon
              elsif close
                # flag-only group
              else
                return true
              end
            else
              return true
            end
          end
        end
        index += 1
      end
      false
    end

    private class DefFinder < Crystal::Visitor
      getter names = Set(String).new

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Def)
        @names << node.name
        true
      end
    end

    # Ruby method name → Crystal method name, for calls with no arguments.
    #
    # Caveat: these are renames by name only, applied without receiver type
    # information. `include?` → `includes?` holds for String, Array, Range and
    # Enumerable, but not for Hash (Ruby's Hash#include? tests keys, and
    # Crystal's Hash spells that `has_key?`). Disambiguating needs the typed
    # AST, which is what the semantic layer is for.
    RENAMES = {
      # Ruby's attribute macros have direct Crystal macro equivalents.
      "attr_reader"   => "getter",
      "attr_accessor" => "property",
      "attr_writer"   => "setter",
      # `fail` is Ruby's alias for `raise`.
      "fail" => "raise",
      # Crystal spells Enumerable#inject as reduce.
      "inject" => "reduce",
      # Aliases Crystal does not define under the Ruby spelling.
      "detect"       => "find",
      "collect"      => "map",
      "find_all"     => "select",
      "find_index"   => "index",
      "exclude_end?" => "excludes_end?",
      "to_str"       => "to_s",
      "byteslice"    => "byte_slice",
      "getbyte"      => "byte_at?",
      "key?"         => "has_key?",
      "member?"      => "includes?",
      "match?"       => "matches?",
      # Ruby returns the first n / skips the first n; Crystal uses different
      # names for the same operations.
      "filter_map" => "compact_map",
      # Object identity in Crystal is same?.
      # For value types (Symbol, Integer) identity is equality; Crystal has no
      # Object#same? for them. `==` is correct there and close enough elsewhere.
      "equal?" => "==",
      "take"   => "first",
      "drop"   => "skip",
      # Compile-time introspection; Crystal has it under a different spelling.
      "respond_to?" => "responds_to?",
      # Crystal spells the current-directory magic constant in upper case.
      "__dir__"       => "__DIR__",
      "length"        => "size",
      "include?"      => "includes?",
      "start_with?"   => "starts_with?",
      "end_with?"     => "ends_with?",
      "delete_prefix" => "lchop",
      "delete_suffix" => "rchop",
    }

    # Ruby's Kernel conversion functions are global calls; Crystal spells them
    # as methods on the value. `Integer(data)` -> `data.to_i`.
    # Kernel#format is String#% in Crystal.
    def format_call(node : Crystal::Call) : Crystal::ASTNode?
      return nil unless node.name == "format" && node.obj.nil? && node.args.size >= 1
      format_string = node.args[0].transform(self).as(Crystal::ASTNode)
      inspected = Set(Int32).new
      if (literal = format_string).is_a?(Crystal::StringLiteral)
        source = literal.as(Crystal::StringLiteral).value
        if (rewritten = percent_p_to_inspect(source))
          source, inspected = rewritten
          format_string = Crystal::StringLiteral.new(source).at(literal.location)
        end
      end

      values = if node.args.size > 1
                 args = node.args[1..].map_with_index do |a, index|
                   converted = a.transform(self).as(Crystal::ASTNode)
                   if inspected.includes?(index)
                     Crystal::Call.new(converted, "inspect").as(Crystal::ASTNode)
                   else
                     converted
                   end
                 end
                 Crystal::ArrayLiteral.new(args)
               elsif (literal = format_string).is_a?(Crystal::StringLiteral) &&
                     !literal.as(Crystal::StringLiteral).value.includes?('%')
                 # No conversion specifiers: the format string is just a string.
                 return format_string
               else
                 # A lone format string may still contain %% or a lone %%;
                 # Crystal's `%` needs a value list, so supply an empty one.
                 Crystal::ArrayLiteral.new([] of Crystal::ASTNode,
                   of: Crystal::Path.new("Nil"))
               end
      rewritten = Crystal::Call.new(format_string, "%", [values.as(Crystal::ASTNode)])
      rewritten.location = node.location
      rewritten
    end

    # Ruby's %p formats the argument with #inspect; Crystal's formatter has no
    # %p. In a literal format string, rewrite each %p to %s and record the
    # argument position so the argument is wrapped in `.inspect`. Returns nil
    # when there is no %p to rewrite. A non-literal format string cannot be
    # inspected this way and is left to Crystal's formatter (which will raise).
    private def percent_p_to_inspect(format : String) : {String, Set(Int32)}?
      chars = format.chars
      output = [] of Char
      inspected = Set(Int32).new
      argument = 0
      i = 0
      while i < chars.size
        char = chars[i]
        unless char == '%'
          output << char
          i += 1
          next
        end
        break if i + 1 >= chars.size
        if chars[i + 1] == '%'
          output << '%' << '%'
          i += 2
          next
        end

        start = i
        i += 1
        while i < chars.size && "#0-+ ".includes?(chars[i])
          i += 1
        end
        while i < chars.size && chars[i].ascii_number?
          i += 1
        end
        if i < chars.size && chars[i] == '.'
          i += 1
          while i < chars.size && chars[i].ascii_number?
            i += 1
          end
        end
        break if i >= chars.size

        conversion = chars[i]
        start.upto(i) { |index| output << chars[index] }
        if conversion == 'p'
          output.pop
          output << 's'
          inspected << argument
        end
        argument += 1
        i += 1
      end
      return nil if inspected.empty?
      {output.join, inspected}
    end

    CONVERSIONS = {
      "Integer" => "to_i",
      "Float"   => "to_f",
      "String"  => "to_s",
    }

    # Ruby's `each` returns an Enumerator when called without a block, so
    # `h.each.inject(...)` is idiomatic there. Crystal's `each` returns an
    # iterator that does not respond to the Enumerable methods, but the
    # receiver itself does -- so the `each` hop is dropped.
    ENUMERATOR_METHODS = %w[inject reduce map select reject each_with_object
      sort_by group_by partition min_by max_by sum count
      any? all? none? find detect flat_map each_slice]

    def transform(node : Crystal::Call) : Crystal::ASTNode
      # Crystal has no constant visibility; the declaration is dropped.
      if node.obj.nil? && node.name == "private_constant" && node.block.nil?
        Notes.record("PrivateConstant", "", 0, 0)
        return Crystal::Nop.new.as(Crystal::ASTNode)
      end

      # Ruby can change method visibility after definition; Crystal's
      # visibility lives on the Def, so drop the assertion and leave the
      # method public (internal calls are unchanged).
      if node.obj.nil? && node.name.in?("private_class_method", "public_class_method",
           "private_method", "public_method") && node.block.nil?
        Notes.record("PrivateMethodVisibility", "", 0, 0)
        return Crystal::Nop.new.as(Crystal::ASTNode)
      end

      # Crystal has no object freezing, and a method call in a constant
      # initializer is not a valid constant value. `expr.freeze` returns expr
      # in Ruby; drop the call (the FROZEN shim still provides Object#freeze
      # for explicit `super` calls in Ruby-defined freeze overrides).
      if node.name == "freeze" && node.args.empty? && node.named_args.nil? &&
         node.block.nil? && (obj = node.obj)
        return obj.transform(self).as(Crystal::ASTNode)
      end

      # Ruby's Float#round/ceil/floor return Integers when no digits argument
      # is given; Crystal's return Float64. Remember to convert the result after
      # the call has been rewritten and its children transformed.
      integer_result = false

      # Ruby's padding methods take a String pad; Crystal takes a Char. A
      # one-character literal is the only case that can convert; a longer pad
      # string repeats to fill the width, so route it to a helper.
      if node.name.in?("center", "ljust", "rjust") && node.obj && node.args.size == 2 &&
         (pad = node.args[1]).is_a?(Crystal::StringLiteral)
        pad_value = pad.as(Crystal::StringLiteral).value
        if pad_value.size == 1
          node.args = [
            node.args[0],
            Crystal::CharLiteral.new(pad_value[0]).as(Crystal::ASTNode),
          ]
        else
          receiver = node.obj.not_nil!
          node.name = "__#{node.name}"
          node.obj = Crystal::Path.new(["Railcar"])
          node.args = [receiver, node.args[0], pad] of Crystal::ASTNode
        end
      end

      # `inject(:+)` passes the operator as a symbol; Crystal's reduce needs a
      # block, but it has sum/product for exactly these two cases.
      if node.name.in?("inject", "reduce") && node.args.size == 1 &&
         (sym = node.args[0]).is_a?(Crystal::SymbolLiteral)
        case sym.as(Crystal::SymbolLiteral).value
        when ":+", "+" then node.name = "sum"
        when ":*", "*" then node.name = "product"
        end
        node.args = [] of Crystal::ASTNode
      end

      # Ruby's count with no argument is a size; Crystal's count requires one.
      if node.name == "count" && node.args.empty? && node.block.nil? && node.obj &&
         !node.obj.as(Crystal::ASTNode).is_a?(Crystal::Path)
        node.name = "size"
      end

      # Range#cover? is Range#includes?.
      node.name = "includes?" if node.name == "cover?"

      # `node.named_args` still holds `invalid: :replace` if KeywordArguments
      # has not folded it (for example when the filter is invoked alone).
      if node.name == "encode" && node.obj && node.args.size == 1 &&
         (named = node.named_args) && (invalid = named.find { |na| na.name == "invalid" })
        encoding = node.args[0]
        if encoding.is_a?(Crystal::StringLiteral) &&
           encoding.as(Crystal::StringLiteral).value.downcase.delete("-").in?("utf8", "utf_8") &&
           (value = invalid.value).is_a?(Crystal::SymbolLiteral) &&
           value.as(Crystal::SymbolLiteral).value.lchop(':') == "replace"
          node.name = "scrub"
          node.args = [] of Crystal::ASTNode
          node.named_args = nil
        end
      end

      # Ruby's `str.encode("utf-8", invalid: :replace)` is the idiom for
      # scrubbing invalid bytes into a valid UTF-8 String. Crystal's
      # String#encode returns Bytes (the raw encoding conversion), while
      # String#scrub is the method with the same result for this common case.
      if node.name == "encode" && node.obj && node.args.size == 2 &&
         (encoding = node.args[0]).is_a?(Crystal::StringLiteral) &&
         (options = node.args[1]).is_a?(Crystal::HashLiteral) &&
         encoding.as(Crystal::StringLiteral).value.downcase.delete("-").in?("utf8", "utf_8")
        entries = options.as(Crystal::HashLiteral).entries
        if entries.size == 1
          key = entries[0].key
          value = entries[0].value
          if key.is_a?(Crystal::SymbolLiteral) &&
             key.as(Crystal::SymbolLiteral).value.lchop(':') == "invalid" &&
             value.is_a?(Crystal::SymbolLiteral) &&
             value.as(Crystal::SymbolLiteral).value.lchop(':') == "replace"
            node.name = "scrub"
            node.args = [] of Crystal::ASTNode
          end
        end
      end

      # Ruby's String#lines keeps each line's terminator; Crystal's strips it.
      # Rename our zero-argument form to a shim that preserves Ruby semantics.
      if node.name == "lines" && node.obj && node.args.empty? &&
         node.named_args.nil? && node.block.nil? &&
         !@defined_methods.includes?("lines")
        node.name = "__lines"
      end

      # Ruby's catch/throw non-local control flow maps to a tagged exception
      # helper. Leave user-defined catch/throw methods alone.
      if node.obj.nil? && node.name == "catch" && node.args.size == 1 &&
         node.block && !@defined_methods.includes?("catch")
        node.name = "__catch"
        node.obj = Crystal::Path.new(["Railcar"])
      elsif node.obj.nil? && node.name == "throw" && node.args.size.in?(1, 2) &&
            !@defined_methods.includes?("throw")
        node.name = "__throw"
        node.obj = Crystal::Path.new(["Railcar"])
        node.args << Crystal::NilLiteral.new.as(Crystal::ASTNode) if node.args.size == 1
      end

      # Ruby's sum defaults its accumulator to 0. Crystal's zero-argument sum
      # on an empty splat array (Array(NoReturn)) yields an empty array rather
      # than 0; passing the 0 initial matches Ruby for numeric collections.
      if node.name == "sum" && node.obj && node.args.empty? &&
         node.named_args.nil? && node.block.nil? &&
         !@defined_methods.includes?("sum")
        node.args = [Crystal::NumberLiteral.new("0").as(Crystal::ASTNode)]
      end

      # Ruby's String#slice(i, n) is Crystal's str[i, n].
      if node.name == "slice" && node.args.size == 2 && node.obj
        node.name = "[]"
        node.obj = node.obj.try(&.transform(self))
        node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
        return node
      end

      if formatted = format_call(node)
        return formatted
      end

      # Ruby rounds halfway cases away from zero (12.345.round(2) == 12.35,
      # 2.5.round == 3); Crystal's Number#round defaults to ties-to-even
      # (12.34, 2). Crystal has the Ruby mode under mode: :ties_away. Ruby's
      # half: :up/:even keyword maps onto the same modes.
      if node.name == "round" && node.obj && node.block.nil?
        no_args = node.args.empty? && (node.named_args.nil? || node.named_args.try(&.empty?))
        integer_result = true if no_args && Types.infer(node.obj) == "Float64"
        applied = false
        if named = node.named_args
          if half = named.find { |na| na.name == "half" }
            value = half.value
            if value.is_a?(Crystal::SymbolLiteral)
              mode = case value.as(Crystal::SymbolLiteral).value
                     when ":up", "up"     then "ties_away"
                     when ":even", "even" then "ties_even"
                     end
              if mode
                named.reject! { |na| na.name == "half" }
                if node.args.empty?
                  node.args = [Crystal::SymbolLiteral.new(mode).as(Crystal::ASTNode)]
                else
                  named << Crystal::NamedArgument.new(
                    "mode", Crystal::SymbolLiteral.new(mode).as(Crystal::ASTNode))
                end
                applied = true
              end
            end
          end
        end
        unless applied
          if node.args.empty?
            if node.named_args.nil? || node.named_args.try(&.empty?)
              node.args = [Crystal::SymbolLiteral.new("ties_away").as(Crystal::ASTNode)]
            end
          else
            (node.named_args ||= [] of Crystal::NamedArgument) <<
              Crystal::NamedArgument.new(
                "mode", Crystal::SymbolLiteral.new("ties_away").as(Crystal::ASTNode))
          end
        end
      end

      if node.name.in?("ceil", "floor") && node.obj && node.args.empty? &&
         node.named_args.nil? && node.block.nil? &&
         Types.infer(node.obj) == "Float64"
        integer_result = true
      end

      # Ruby's Object.new creates a bare object; Crystal's Object cannot be
      # instantiated directly. A generated plain subclass keeps Object ancestry
      # while changing the class identity, so the rewrite is marked.
      if node.name == "new" && node.args.empty? && node.named_args.nil? &&
         node.block.nil? && (obj = node.obj).is_a?(Crystal::Path) &&
         obj.as(Crystal::Path).names == ["Object"]
        rewritten = Crystal::Call.new(
          Crystal::Path.new(["Railcar"]), "__object_new", [] of Crystal::ASTNode)
        rewritten.location = node.location
        loc = node.location
        file = loc.try(&.filename).try(&.to_s) || ""
        note = Notes.record("ObjectNew", file,
          loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
        Notes.tag(rewritten, note)
        return rewritten
      end

      # Ruby's Hash.new(default) has no key type in Crystal; defaulting the key
      # to the scalar Any union lets the common scalar-keyed case type-check
      # while keeping the default's value type when it is known.
      if node.name == "new" && node.args.size == 1 && node.named_args.nil? &&
         node.block.nil? && (obj = node.obj).is_a?(Crystal::Path) &&
         obj.as(Crystal::Path).names == ["Hash"]
        default = node.args[0].transform(self).as(Crystal::ASTNode)
        value_type = Types.infer(default)
        value_type = "Railcar::Any" if value_type.nil? || value_type == "Nil"
        hash_type = Crystal::Generic.new(
          Crystal::Path.new("Hash"),
          [Crystal::Path.new(["Railcar", "Any"]).as(Crystal::ASTNode),
           Crystal::Parser.parse(value_type).as(Crystal::ASTNode)] of Crystal::ASTNode).as(Crystal::ASTNode)
        rewritten = Crystal::Call.new(hash_type, "new", [default] of Crystal::ASTNode)
        rewritten.location = node.location
        return rewritten
      end

      # Ruby's Kernel#Array converts a value to an Array: nil -> [], an Array
      # stays itself, scalars become one-element Arrays. Literal cases emit
      # real ArrayLiterals so downstream inference sees their element type.
      if node.obj.nil? && node.name == "Array" && node.args.size == 1 &&
         node.named_args.nil? && node.block.nil?
        argument = node.args[0].transform(self).as(Crystal::ASTNode)
        if argument.is_a?(Crystal::NilLiteral)
          rewritten = Crystal::ArrayLiteral.new([] of Crystal::ASTNode,
            of: Crystal::Path.new("Nil")).as(Crystal::ASTNode)
          rewritten.location = node.location
          return rewritten
        elsif argument.is_a?(Crystal::ArrayLiteral)
          return argument
        elsif argument.is_a?(Crystal::NumberLiteral) ||
              argument.is_a?(Crystal::StringLiteral) ||
              argument.is_a?(Crystal::SymbolLiteral) ||
              argument.is_a?(Crystal::BoolLiteral) ||
              argument.is_a?(Crystal::CharLiteral)
          rewritten = Crystal::ArrayLiteral.new([argument] of Crystal::ASTNode).as(Crystal::ASTNode)
          rewritten.location = node.location
          return rewritten
        else
          rewritten = Crystal::Call.new(
            Crystal::Path.new(["Railcar"]), "__array", [argument] of Crystal::ASTNode)
          rewritten.location = node.location
          return rewritten
        end
      end

      # Ruby's nil.to_i (and to_f) return the numeric zero.
      if node.obj.is_a?(Crystal::NilLiteral) && node.args.empty? &&
         node.named_args.nil? && node.block.nil?
        if node.name == "to_i"
          rewritten = Crystal::NumberLiteral.new("0").as(Crystal::ASTNode)
          rewritten.location = node.location
          return rewritten
        elsif node.name == "to_f"
          rewritten = Crystal::NumberLiteral.new("0.0").as(Crystal::ASTNode)
          rewritten.location = node.location
          return rewritten
        end
      end

      if node.obj.nil? && (conversion = CONVERSIONS[node.name]?) &&
         node.block.nil? &&
         (node.args.size == 1 || (node.name == "Integer" && node.args.size == 2))
        argument = node.args[0].transform(self).as(Crystal::ASTNode)
        # Ruby's Integer(str, base) maps directly to Crystal's String#to_i(base).
        rest = node.args[1..].map(&.transform(self).as(Crystal::ASTNode))
        rewritten = Crystal::Call.new(argument, conversion, rest)
        rewritten.location = node.location
        return rewritten
      end

      # Ruby's Set.new has no element type; Crystal's Set(T) needs one. The
      # observed-union type preserves every value kind at the cost of erasing
      # the element type in method signatures over the set.
      if node.name == "new" && node.block.nil? &&
         (obj = node.obj).is_a?(Crystal::Path) && obj.as(Crystal::Path).names == ["Set"]
        node.obj = Crystal::Generic.new(
          Crystal::Path.new("Set"),
          [Crystal::Path.new(["Railcar", "Any"]).as(Crystal::ASTNode)] of Crystal::ASTNode)
        note = Notes.record("CollectionTypeFallback", "", 0, 0)
        Notes.tag(node, note)
      end

      # Ruby parses `BigDecimal(x)` (and similar Kernel-style constructors)
      # as a bare method call; Crystal parses a capitalised name as a type and
      # rejects the parenthesis form. Construct the value instead, and mark
      # it since a Ruby method with an uppercase name would not be called.
      if node.obj.nil? && node.block.nil? && !node.args.empty? &&
         (name = node.name) && ('A'..'Z').includes?(name[0])
        args = node.args.map(&.transform(self).as(Crystal::ASTNode))
        rewritten = Crystal::Call.new(Crystal::Path.new(name), "new", args)
        rewritten.location = node.location
        note = Notes.record("CapitalizedCall", "", 0, 0)
        Notes.tag(rewritten, note)
        return rewritten
      end

      if replacement = RENAMES[node.name]?
        node.name = replacement
      end

      # Crystal strings are always UTF-8, so forcing an encoding is identity.
      if node.name == "force_encoding" && node.args.size == 1 && (obj = node.obj)
        return obj.transform(self).as(Crystal::ASTNode)
      end

      # Ruby's `raise(SomeError)` / `raise(SomeError, "message")` takes an
      # exception class, while Crystal's raise takes an exception instance.
      if node.name == "raise" && node.obj.nil? &&
         node.args[0].is_a?(Crystal::Path)
        if node.args.size == 1
          node.args = [Crystal::Call.new(node.args[0], "new").as(Crystal::ASTNode)]
        elsif node.args.size == 2
          node.args = [Crystal::Call.new(node.args[0], "new", [node.args[1]]).as(Crystal::ASTNode)]
        end
      end

      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))

      # `recv.each.inject(...)` -> `recv.inject(...)`
      if ENUMERATOR_METHODS.includes?(node.name) &&
         (obj = node.obj) && obj.is_a?(Crystal::Call)
        inner = obj.as(Crystal::Call)
        if inner.name == "each" && inner.args.empty? && inner.block.nil? && (receiver = inner.obj)
          node.obj = receiver
        end
      end
      node.named_args = node.named_args.try(&.map { |na|
        Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
      })
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      # Ruby's instance_of? tests exact class identity. Crystal has no
      # instance_of?; emit is_a? so the compiler narrows the branch's type,
      # accepting the subclass divergence and marking it.
      if node.name == "instance_of?" && (obj = node.obj) && node.args.size == 1 &&
         node.named_args.nil? && node.block.nil?
        rewritten = Crystal::Call.new(obj, "is_a?",
          [node.args[0]] of Crystal::ASTNode)
        rewritten.location = node.location
        loc = node.location
        note = Notes.record("InstanceOf", loc.try(&.filename).try(&.to_s) || "",
          loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
        Notes.tag(rewritten, note)
        return rewritten
      end

      if node.name == "/" && node.obj && node.args.size == 1 &&
         node.named_args.nil? && node.block.nil?
        if rewritten = rewrite_division(node)
          return rewritten
        end
      end

      # `:method.to_proc.call(receiver, *args)` invokes the named method on the
      # first argument; avoid materializing a Symbol-bearing Proc.
      if node.name == "call" && (proc_call = node.obj.is_a?(Crystal::Call) ? node.obj.as(Crystal::Call) : nil)
        if proc_call.name == "to_proc" && proc_call.args.empty? && proc_call.block.nil? &&
           proc_call.named_args.nil? && (sym = proc_call.obj).is_a?(Crystal::SymbolLiteral) &&
           !node.args.empty?
          method_name = sym.as(Crystal::SymbolLiteral).value.lchop(':')
          rewritten = Crystal::Call.new(
            node.args[0], method_name,
            node.args[1..].map(&.as(Crystal::ASTNode)))
          rewritten.location = node.location
          return rewritten
        end
      end

      # `["a", "b"].map(&:to_sym)` over literal strings can produce compile-time
      # symbols; a general runtime String#to_sym remains impossible in Crystal.
      if node.name == "map" && node.args.empty? && (block = node.block) &&
         block.args.size == 1 && (array = node.obj).is_a?(Crystal::ArrayLiteral)
        if body = block.body.as?(Crystal::Call)
          if body.name == "to_sym" && body.args.empty? && body.named_args.nil? &&
             body.block.nil? && (var = body.obj).is_a?(Crystal::Var) &&
             var.as(Crystal::Var).name == block.args[0].name
            elements = array.as(Crystal::ArrayLiteral).elements
            if !elements.empty? && elements.all?(&.is_a?(Crystal::StringLiteral))
              symbols = [] of Crystal::ASTNode
              elements.each do |element|
                text = element.as(Crystal::StringLiteral).value
                symbols << Crystal::SymbolLiteral.new(text).as(Crystal::ASTNode)
              end
              rewritten = Crystal::ArrayLiteral.new(symbols).as(Crystal::ASTNode)
              rewritten.location = node.location
              return rewritten
            end
          end
        end
      end

      # Ruby's start_with?/end_with? take any number of prefixes/suffixes;
      # Crystal's starts_with?/ends_with? take one. Pass the alternatives as
      # an Array through a helper so the receiver is evaluated once.
      if node.name.in?("starts_with?", "ends_with?") && (receiver = node.obj) &&
         node.args.size > 1 && node.block.nil? && node.named_args.nil?
        helper = node.name == "starts_with?" ? "__starts_with" : "__ends_with"
        rewritten = Crystal::Call.new(
          Crystal::Path.new(["Railcar"]), helper,
          [receiver, Crystal::ArrayLiteral.new(node.args).as(Crystal::ASTNode)] of Crystal::ASTNode)
        rewritten.location = node.location
        return rewritten
      end

      # Ruby's String#scan returns matched Strings (or arrays of captures), and
      # yields captures as separate block parameters, while Crystal returns/yields
      # Regex::MatchData. Rewrite to helpers matching Ruby's result/yield shape.
      if node.name == "scan" && (receiver = node.obj) && node.args.size == 1 &&
         node.named_args.nil?
        pattern_arg = node.args[0]
        if block = node.block.as?(Crystal::Block)
          transformed_receiver = receiver.transform(self).as(Crystal::ASTNode)
          transformed_pattern = pattern_arg.transform(self).as(Crystal::ASTNode)
          @@scan_temp += 1
          match_var = Crystal::Var.new("__railcar_match#{@@scan_temp}")
          offset_var = Crystal::Var.new("__railcar_offset#{@@scan_temp}")
          prelude = [] of Crystal::ASTNode
          size_call = Crystal::Call.new(match_var.clone, "size")
          offset_value = Crystal::If.new(
            Crystal::Call.new(size_call, ">", [Crystal::NumberLiteral.new("1").as(Crystal::ASTNode)]),
            Crystal::NumberLiteral.new("1"), Crystal::NumberLiteral.new("0"))
          prelude << Crystal::Assign.new(offset_var.clone, offset_value).as(Crystal::ASTNode)
          inner_body = block.body
          block.args.each_with_index do |arg, index|
            next if arg.name.empty?
            index_expr = Crystal::Call.new(offset_var.clone, "+",
              [Crystal::NumberLiteral.new(index.to_s).as(Crystal::ASTNode)])
            capture = Crystal::Call.new(match_var.clone, "[]",
              [index_expr.as(Crystal::ASTNode)] of Crystal::ASTNode)
            prelude << Crystal::Assign.new(Crystal::Var.new(arg.name), capture).as(Crystal::ASTNode)
          end
          inner_body = inner_body.transform(self).as(Crystal::ASTNode)
          statements = if existing = inner_body.as?(Crystal::Expressions)
                         prelude + existing.expressions
                       else
                         prelude + [inner_body]
                       end
          new_block = Crystal::Block.new(args: [match_var], body: Crystal::Expressions.new(statements))
          new_block.location = block.location
          rewritten = Crystal::Call.new(transformed_receiver, "scan",
            [transformed_pattern] of Crystal::ASTNode, block: new_block)
          rewritten.location = node.location
          return rewritten
        end
        if node.block.nil?
          safe_scan = case pattern_arg
                      when Crystal::RegexLiteral
                        regex = pattern_arg.as(Crystal::RegexLiteral)
                        if source = regex.value.as?(Crystal::StringLiteral)
                          !has_capturing_group?(source.value)
                        else
                          false
                        end
                      when Crystal::Path
                        path = pattern_arg.as(Crystal::Path)
                        constant_no_captures?(path.names.join("::")) ||
                          constant_no_captures?(path.names.last)
                      else
                        false
                      end
          helper = if safe_scan
                     "__scan"
                   else
                     captures = case pattern_arg
                                when Crystal::RegexLiteral
                                  regex = pattern_arg.as(Crystal::RegexLiteral)
                                  source = regex.value.as?(Crystal::StringLiteral)
                                  source ? has_capturing_group?(source.value) : false
                                when Crystal::Path
                                  path = pattern_arg.as(Crystal::Path)
                                  @constant_nodes.has_key?(path.names.join("::")) ||
                                    @constant_nodes.has_key?(path.names.last)
                                else
                                  false
                                end
                     captures ? "__scan_captures" : nil
                   end
          if helper
            rewritten = Crystal::Call.new(
              Crystal::Path.new(["Railcar"]), helper,
              [receiver.transform(self).as(Crystal::ASTNode),
               pattern_arg.transform(self).as(Crystal::ASTNode)] of Crystal::ASTNode)
            rewritten.location = node.location
            return rewritten
          end
        end
      end

      # Ruby's Array#zip pads shorter inputs with nil and returns Arrays;
      # Crystal's Enumerable#zip raises and returns Tuples.
      if node.name == "zip" && (obj = node.obj) && node.args.size == 1 &&
         node.named_args.nil? && node.block.nil?
        rewritten = Crystal::Call.new(
          Crystal::Path.new(["Railcar"]), "__zip",
          [obj, node.args[0]] of Crystal::ASTNode)
        rewritten.location = node.location
        return rewritten
      end

      # Ruby's Enumerable#partition returns a two-element Array; Crystal returns
      # a Tuple, whose inspect is `{...}`. Materialize it as an Array.
      if node.name == "partition" && node.obj && node.args.empty? &&
         node.named_args.nil? && node.block
        rewritten = Crystal::Call.new(node, "to_a")
        rewritten.location = node.location
        return rewritten
      end

      # `ary.each_with_index.map { |x, i| ... }` is an eager Array in Ruby;
      # Crystal's iterator chain is lazy and inspects as an Iterator.
      if node.name == "map" && node.block && (raw_obj = node.obj)
        if obj = raw_obj.as?(Crystal::Call)
          if obj.name == "each_with_index" && obj.args.empty? && obj.block.nil? &&
             (receiver = obj.obj)
            node.obj = receiver
            node.name = "map_with_index"
          end
        end
      end

      # Ruby's puts prints an Array one element per line (recursively); Crystal
      # prints the array's inspect representation.
      if node.obj.nil? && node.name == "puts" && node.args.size == 1 &&
         node.named_args.nil? && node.block.nil?
        if (type = Types.infer(node.args[0])) && type.starts_with?("Array(")
          node.obj = Crystal::Path.new(["Railcar"])
          node.name = "__puts"
        end
      end

      if integer_result
        result = Crystal::Call.new(node, "to_i")
        result.location = node.location
        return result
      end

      node
    end

    INTEGER_TYPES = %w[Int8 Int16 Int32 Int64 Int128 UInt8 UInt16 UInt32 UInt64 UInt128]
    FLOAT_TYPES   = %w[Float32 Float64]

    private def numeric_type?(type : String?) : Bool
      return false unless type
      INTEGER_TYPES.includes?(type) || FLOAT_TYPES.includes?(type)
    end

    # Ruby divides integers with floor division (`-7 / 2 == -4`) while
    # Crystal's `/` always produces a float; Crystal spells integer floor
    # division `//`. When both types are statically visible, emit the direct
    # operator. When either type is unknown, route through the shim, which
    # dispatches on the runtime types and falls back to the receiver's own `/`
    # for non-numeric objects.
    private def rewrite_division(node : Crystal::Call) : Crystal::ASTNode?
      left = node.obj.not_nil!
      right = node.args[0]
      left_type = Types.infer(left)
      right_type = Types.infer(right)
      if left_type && right_type && numeric_type?(left_type) && numeric_type?(right_type)
        if INTEGER_TYPES.includes?(left_type) && INTEGER_TYPES.includes?(right_type)
          node.name = "//"
        end
        return nil
      end

      rewritten = Crystal::Call.new(
        Crystal::Path.new(["Railcar"]), "__div",
        [left, right] of Crystal::ASTNode)
      rewritten.location = node.location
      rewritten.as(Crystal::ASTNode)
    end
  end
end
