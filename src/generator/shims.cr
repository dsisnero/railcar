# Shims for Ruby API that has no Crystal equivalent at all.
#
# The method renames filter covers differences of *spelling* (`inject`/`reduce`,
# `key?`/`has_key?`). This covers differences of *behaviour*: methods Crystal
# simply does not have, where the only options are implement them or fail.
#
# Shims are injected into the emitted source only when it references them, so a
# program that needs none stays clean. This mirrors how the Railcar::Any alias is
# added -- the output should look like hand-written Crystal unless it genuinely
# needs help.
#
# Prior art: github.com/trans/ruby.cr is the same idea as a shard (it ships
# `Enumerable#include?`, `File.exist?` and `File.readlines`). Rather than depend
# on it, the shims live here so they can be added as concrete failures are hit,
# and each one is small enough to audit.

module Railcar
  module Shims
    # Array#pack -- Ruby's binary/character packing. Crystal has no equivalent.
    # Only the formats actually encountered are implemented; anything else
    # raises rather than returning a plausible wrong answer.
    ARRAY_PACK = <<-CRYSTAL
      class Array(T)
        # Ruby's pack, for the formats this codebase uses.
        def pack(format : String) : String
          case format
          when "U*" # codepoints to a UTF-8 string
            String.build do |io|
              each { |codepoint| io << codepoint.as(Int32).chr }
            end
          else
            raise NotImplementedError.new("Array#pack(\#{format.inspect}) is not implemented by railcar's ruby_compat")
          end
        end
      end
      CRYSTAL

    # Ruby's Object#then (alias of yield_self) yields the receiver and returns
    # the block's value. Crystal has tap, which returns the receiver instead.
    # Defined on both roots because primitives are structs, not Objects.
    OBJECT_THEN = <<-CRYSTAL
      abstract struct Value
        def then(&)
          yield self
        end
      end

      class Object
        def then(&)
          yield self
        end
      end
      CRYSTAL

    # Ruby's Hash#fetch(key) raises when the key is missing; Crystal only has
    # the two-argument form.
    HASH_FETCH = <<-CRYSTAL
      class Hash(K, V)
        def fetch(key : K) : V
          self[key]
        end
      end
      CRYSTAL

    # Ruby's Hash#sort returns an Array of [key, value] Arrays. Crystal's Hash
    # has to_a (Tuples) and sort_by, but no sort; return Arrays so #inspect
    # matches Ruby's [[:a, 1], [:b, 2]] rather than Crystal's tuple braces.
    HASH_SORT = <<-CRYSTAL
      class Hash(K, V)
        def sort : Array(Array(K | V))
          pairs = [] of Tuple(K, V)
          each { |key, value| pairs << {key, value} }
          pairs.sort { |a, b| a[0] <=> b[0] }.map { |pair| [pair[0], pair[1]] of K | V }
        end
      end
      CRYSTAL

    # Ruby's `/` divides integers with floor division and returns a Float when
    # either side is a Float. Crystal's `/` always returns a Float, and `//`
    # always floors; route unknown operand types through overloads so both
    # runtime cases match Ruby, with a fallback for user-defined operators.
    DIVISION = <<-CRYSTAL
      module Railcar
        def self.__div(a : Int, b : Int)
          a // b
        end

        def self.__div(a : Int, b : Float)
          a / b
        end

        def self.__div(a : Float, b : Int)
          a / b
        end

        def self.__div(a : Float, b : Float)
          a / b
        end

        def self.__div(a, b)
          a / b
        end
      end
      CRYSTAL

    # Ruby's catch/throw unwind control flow to the matching catch tag. Crystal
    # has no non-local throw, so use a generic exception carrying the tag and
    # value; only the helper catches it, and it re-raises non-matching tags.
    CATCH_THROW = <<-CRYSTAL
      class Railcar::CatchThrow(T, V) < Exception
        getter tag : T
        getter value : V

        def initialize(@tag : T, @value : V)
          super("throw")
        end
      end

      module Railcar
        def self.__throw(tag : T, value : V) forall T, V
          raise CatchThrow(T, V).new(tag, value)
        end

        def self.__catch(tag : T, &) forall T
          begin
            yield
          rescue ex : CatchThrow
            raise ex unless ex.tag == tag
            ex.value
          end
        end
      end
      CRYSTAL

    # Ruby's Object.new and Kernel#Array conversions.
    OBJECT_NEW = <<-CRYSTAL
      module Railcar
        class PlainObject
        end

        def self.__object_new
          PlainObject.new
        end
      end
      CRYSTAL

    RUBY_ARRAY = <<-CRYSTAL
      module Railcar
        def self.__array(value : Nil)
          [] of Nil
        end

        def self.__array(value : Array)
          value
        end

        def self.__array(value)
          [value]
        end
      end
      CRYSTAL

    # Ruby 3.4+/4 prints symbol-keyed Hash entries with label syntax
    # (`{a: 1}` / `{"with space": 2}`) instead of Crystal's `{:a => 1}`.
    HASH_INSPECT = <<-CRYSTAL
      class Hash(K, V)
        def inspect(io : IO) : Nil
          io << '{'
          first = true
          each do |key, value|
            io << ", " unless first
            first = false
            if key.is_a?(Symbol)
              name = key.to_s
              if name.matches?(/\\A[a-zA-Z_]\\w*[!?]?\\z/)
                io << name << ": "
              else
                io << name.inspect << ": "
              end
            else
              key.inspect(io)
              io << " => "
            end
            value.inspect(io)
          end
          io << '}'
        end

        def to_s(io : IO) : Nil
          inspect(io)
        end

        def to_a : Array(Array(K | V))
          result = [] of Array(K | V)
          each { |key, value| result << [key, value] of K | V }
          result
        end

        # Ruby's Hash#[] returns the default value for a missing key (or nil
        # when no default was given); Crystal's []? always returns nil and
        # ignores the default block installed by Hash.new(default).
        def []?(key) : V?
          self[key]
        rescue KeyError
          nil
        end
      end
      CRYSTAL

    # Ruby's String#scan yields matched Strings; Crystal's yields MatchData.
    STRING_SCAN = <<-CRYSTAL
      module Railcar
        def self.__scan(value : String, pattern : Regex) : Array(String)
          value.scan(pattern).map { |match| match[0] }
        end
      end
      CRYSTAL

    # Ruby's start_with?/end_with? accept multiple prefixes/suffixes.
    STRING_STARTS_ENDS = <<-CRYSTAL
      module Railcar
        def self.__starts_with(value : String, patterns : Array(String)) : Bool
          patterns.any? { |pattern| value.starts_with?(pattern) }
        end

        def self.__ends_with(value : String, patterns : Array(String)) : Bool
          patterns.any? { |pattern| value.ends_with?(pattern) }
        end
      end
      CRYSTAL

    # Ruby's String#swapcase swaps ASCII letter case.
    STRING_SWAPCASE = <<-CRYSTAL
      class String
        def swapcase : String
          String.build do |io|
            each_char do |char|
              io << (char.lowercase? ? char.upcase : char.uppercase? ? char.downcase : char)
            end
          end
        end
      end
      CRYSTAL

    # Ruby's String#ord returns the first character's codepoint.
    STRING_ORD = <<-CRYSTAL
      class String
        def ord : Int32
          raise ArgumentError.new("empty string") if empty?
          self[0].ord
        end
      end
      CRYSTAL

    # Ruby's String#casecmp/casecmp? compare case-insensitively.
    STRING_CASECMP = <<-CRYSTAL
      class String
        def casecmp(other : String) : Int32
          downcase <=> other.downcase
        end

        def casecmp?(other : String) : Bool
          downcase == other.downcase
        end
      end
      CRYSTAL

    # Ruby's String#sum sums the bytes, starting at an optional initial value.
    STRING_SUM = <<-CRYSTAL
      class String
        def sum(initial : Int32 = 0) : Int32
          bytes.reduce(initial) { |acc, byte| acc + byte.to_i32 }
        end
      end
      CRYSTAL

    # Ruby's center/ljust/rjust repeat a multi-character pad string to fill the
    # width; Crystal's versions only accept a single Char.
    STRING_PADDING = <<-CRYSTAL
      module Railcar
        private def self.__pad_chars(pad : String, count : Int32) : String
          return "" if count <= 0
          raise ArgumentError.new("zero width padding") if pad.empty?
          String.build do |io|
            count.times { |i| io << pad[i % pad.size] }
          end
        end

        def self.__center(value : String, width : Int32, pad : String) : String
          return value if value.size >= width
          total = width - value.size
          left = total // 2
          right = total - left
          __pad_chars(pad, left) + value + __pad_chars(pad, right)
        end

        def self.__ljust(value : String, width : Int32, pad : String) : String
          return value if value.size >= width
          value + __pad_chars(pad, width - value.size)
        end

        def self.__rjust(value : String, width : Int32, pad : String) : String
          return value if value.size >= width
          __pad_chars(pad, width - value.size) + value
        end
      end
      CRYSTAL

    # Ruby's Array#zip pads the shorter side with nil and returns arrays of
    # pairs; Crystal's Enumerable#zip raises on a shorter input and returns
    # tuples.
    ARRAY_ZIP = <<-CRYSTAL
      module Railcar
        def self.__zip(a : Array(T), b : Array(U)) forall T, U
          n = {a.size, b.size}.max
          (0...n).map do |i|
            [i < a.size ? a[i] : nil, i < b.size ? b[i] : nil]
          end
        end
      end
      CRYSTAL

    # Ruby's puts prints an Array one element per line recursively; Crystal's
    # puts prints the array's inspect form.
    PUTS_ARRAY = <<-CRYSTAL
      module Railcar
        def self.__puts(value)
          if value.is_a?(Array)
            value.each { |element| __puts(element) }
          else
            STDOUT.puts(value)
          end
        end
      end
      CRYSTAL

    # Ruby's String#lines keeps each line's terminator; Crystal's strips it.
    STRING_LINES = <<-CRYSTAL
      class String
        def __lines : Array(String)
          each_line(chomp: false).to_a
        end
      end
      CRYSTAL

    # Ruby's frozen? has no meaning in Crystal, where nothing is frozen.
    FROZEN = <<-CRYSTAL
      abstract struct Value
        def frozen?
          true
        end
      end

      class Object
        def frozen?
          false
        end
      end
      CRYSTAL

    # Convert Ruby container values into the exact Crystal generic type a
    # callee declares. Crystal rejects `.as(Array(T))` / `.as(Hash(K, V))`
    # between different generic instantiations, so rebuild the container with
    # runtime-checked element/key/value casts. Recursive for nested containers.
    CONTAINER_COERCE = <<-CRYSTAL
      module Railcar
        def self.__coerce(value, type : T.class) forall T
          {% if T < Array %}
            __to_array(value, {{ T.type_vars[0] }})
          {% elsif T < Hash %}
            __to_hash(value, {{ T.type_vars[0] }}, {{ T.type_vars[1] }})
          {% else %}
            value.as(T)
          {% end %}
        end

        def self.__to_array(value, type : T.class) : Array(T) forall T
          result = [] of T
          if value.is_a?(Array)
            value.each do |element|
              result << __coerce(element, T)
            end
          else
            raise TypeCastError.new("expected Array, got \#{value.class}")
          end
          result
        end

        def self.__to_hash(value, key_type : K.class, value_type : V.class) : Hash(K, V) forall K, V
          result = {} of K => V
          if value.is_a?(Hash)
            value.each do |key, val|
              result[__coerce(key, K)] = __coerce(val, V)
            end
          else
            raise TypeCastError.new("expected Hash, got \#{value.class}")
          end
          result
        end
      end
      CRYSTAL

    # Ruby's NameError family. Crystal has no NameError (const_get/rescue sites
    # use it); RuntimeError is the nearest existing superclass.
    RUBY_NAME_ERROR = <<-CRYSTAL
      class NameError < RuntimeError
      end

      class NoMethodError < NameError
      end
      CRYSTAL

    # Which shim each trigger implies. A trigger is a substring of the emitted
    # source; the shim is prepended when it appears.
    # Which method name implies which shim.
    #
    # Detection walks the AST rather than searching the emitted text. A text
    # trigger was too fragile in both directions: `(1..5).last` contains no
    # "Range", so Range#last never fired, and any incidental mention of a word
    # pulled in a shim that was not needed.
    BY_METHOD = {
      "pack"          => ARRAY_PACK,
      "__to_array"    => CONTAINER_COERCE,
      "__to_hash"     => CONTAINER_COERCE,
      "then"          => OBJECT_THEN,
      "fetch"         => HASH_FETCH,
      "frozen?"       => FROZEN,
      "sort"          => HASH_SORT,
      "__div"         => DIVISION,
      "__lines"       => STRING_LINES,
      "__catch"       => CATCH_THROW,
      "__throw"       => CATCH_THROW,
      "__zip"         => ARRAY_ZIP,
      "__puts"        => PUTS_ARRAY,
      "__scan"        => STRING_SCAN,
      "__starts_with" => STRING_STARTS_ENDS,
      "__ends_with"   => STRING_STARTS_ENDS,
      "swapcase"      => STRING_SWAPCASE,
      "ord"           => STRING_ORD,
      "casecmp"       => STRING_CASECMP,
      "casecmp?"      => STRING_CASECMP,
      "sum"           => STRING_SUM,
      "__center"      => STRING_PADDING,
      "__ljust"       => STRING_PADDING,
      "__rjust"       => STRING_PADDING,
      "inspect"       => HASH_INSPECT,
      "to_s"          => HASH_INSPECT,
      "to_a"          => HASH_INSPECT,
      "[]?"           => HASH_INSPECT,
      "__object_new"  => OBJECT_NEW,
      "__array"       => RUBY_ARRAY,
      "NameError"     => RUBY_NAME_ERROR,
    }

    def self.inject(source : String, ast : Crystal::ASTNode) : String
      needed = [] of String
      wanted = BY_METHOD.keys.to_set
      wanted << "__to_sym"
      found = Names.new(wanted).walk(ast)
      if found.includes?("__to_sym")
        symbols = SymbolCollector.new.walk(ast)
        needed << dynamic_symbol_shim(symbols)
      end
      found.each do |name|
        shim = BY_METHOD[name]?
        needed << shim if shim && !needed.includes?(shim)
      end
      return source if needed.empty?
      needed.join("\n\n") + "\n" + source
    end

    def self.dynamic_symbol_shim(symbols : Array(String)) : String
      lines = ["module Railcar",
               "  def self.__to_sym(value : String) : Symbol"]
      if symbols.empty?
        lines << "    raise ArgumentError.new(\"unknown symbol: \#{value}\")"
      else
        lines << "    case value"
        symbols.uniq.each do |name|
          string = Crystal::StringLiteral.new(name).to_s
          symbol = Crystal::SymbolLiteral.new(name).to_s
          lines << "    when #{string} then #{symbol}"
        end
        lines << "    else"
        lines << "      raise ArgumentError.new(\"unknown symbol: \#{value}\")"
        lines << "    end"
      end
      lines << "  end"
      lines << "end"
      lines.join("\n")
    end

    # Every symbol literal in the program, with Crystal's leading colon
    # normalized away.
    class SymbolCollector < Crystal::Visitor
      getter symbols = [] of String

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::SymbolLiteral)
        @symbols << node.value.lchop(':')
        true
      end

      def walk(node : Crystal::ASTNode?) : Array(String)
        node.try(&.accept(self))
        @symbols
      end
    end

    # Collects the method names actually called anywhere in the program.
    class Names < Crystal::Visitor
      getter found = Set(String).new

      def initialize(@wanted : Set(String))
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Call)
        @found << node.name if @wanted.includes?(node.name)
        true
      end

      def visit(node : Crystal::Path)
        last = node.names.last?
        @found << last if last && @wanted.includes?(last)
        true
      end

      def walk(node : Crystal::ASTNode?) : Set(String)
        node.try(&.accept(self))
        @found
      end
    end
  end
end
