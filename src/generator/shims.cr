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
          to_a.sort { |a, b| a[0] <=> b[0] }.map { |pair| [pair[0], pair[1]] of K | V }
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
          false
        end
      end

      class Object
        def frozen?
          false
        end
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
      "pack"    => ARRAY_PACK,
      "then"    => OBJECT_THEN,
      "fetch"   => HASH_FETCH,
      "frozen?" => FROZEN,
      "sort"    => HASH_SORT,
      "__div"   => DIVISION,
      "__lines" => STRING_LINES,
      "__catch" => CATCH_THROW,
      "__throw" => CATCH_THROW,
      "__zip"   => ARRAY_ZIP,
      "__puts"  => PUTS_ARRAY,
    }

    def self.inject(source : String, ast : Crystal::ASTNode) : String
      needed = [] of String
      Names.new(BY_METHOD.keys.to_set).walk(ast).each do |name|
        shim = BY_METHOD[name]?
        needed << shim if shim && !needed.includes?(shim)
      end
      return source if needed.empty?
      needed.join("\n\n") + "\n" + source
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

      def walk(node : Crystal::ASTNode?) : Set(String)
        node.try(&.accept(self))
        @found
      end
    end
  end
end
