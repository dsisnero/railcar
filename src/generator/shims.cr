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
    class Names
      getter found = Set(String).new

      def initialize(@wanted : Set(String))
      end

      def walk(node : Crystal::ASTNode?) : Set(String)
        return @found unless node

        case node
        when Crystal::Expressions
          node.as(Crystal::Expressions).expressions.each { |e| walk(e) }
        when Crystal::Call
          call = node.as(Crystal::Call)
          @found << call.name if @wanted.includes?(call.name)
          walk(call.obj)
          call.args.each { |a| walk(a) }
          walk(call.block.try(&.body))
        when Crystal::Def
          walk(node.as(Crystal::Def).body)
        when Crystal::VisibilityModifier
          walk(node.as(Crystal::VisibilityModifier).exp)
        when Crystal::ClassDef
          walk(node.as(Crystal::ClassDef).body)
        when Crystal::ModuleDef
          walk(node.as(Crystal::ModuleDef).body)
        when Crystal::If, Crystal::Unless
          walk(node.then); walk(node.else)
        when Crystal::While, Crystal::Until
          walk(node.body)
        when Crystal::Block
          walk(node.as(Crystal::Block).body)
        when Crystal::ProcLiteral
          walk(node.as(Crystal::ProcLiteral).def.body)
        when Crystal::Assign
          walk(node.as(Crystal::Assign).value)
        end

        @found
      end
    end
  end
end
