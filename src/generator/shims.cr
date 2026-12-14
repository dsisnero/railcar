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

    # Which shim each trigger implies. A trigger is a substring of the emitted
    # source; the shim is prepended when it appears.
    TRIGGERS = {
      ".pack(" => ARRAY_PACK,
    }

    def self.inject(source : String) : String
      needed = [] of String
      TRIGGERS.each do |trigger, shim|
        needed << shim if source.includes?(trigger) && !needed.includes?(shim)
      end
      return source if needed.empty?
      needed.join("\n\n") + "\n" + source
    end
  end
end
