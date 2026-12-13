# Prepends the `Railcar::Any` type alias when the emitted program uses it.
#
# `Any` is the fallback for a container with no element evidence: a parameter
# observed only ever receiving `{}` says "a Hash" and nothing more. That has no
# Crystal spelling, because Crystal needs the key and value types.
#
# Crystal gives no way to write a truly universal value type:
#
#   - A recursive alias (`alias Any = ... | Array(Any)`) is rejected, because
#     arrays and hashes are invariant: `Array(Int32)` is not an `Array(Any)`.
#   - `Object` cannot be used as a generic argument at all.
#
# What does work is a closed union. Rather than invent one, it is built from the
# classes the observation run actually produced, which keeps it honest: the
# union is a record of what flowed through the program, not a guess about what
# might. Scalars are always included since arithmetic and string code is
# everywhere.
#
# The alias is only emitted when something references it, so generated code
# stays clean when observations resolved everything.

module Railcar
  module Prelude
    ANY = "Railcar::Any"

    SCALARS = %w[Nil Bool Int32 Int64 Float64 String Symbol Char]

    # Build the alias definition from the observed classes. Any name that is
    # already a scalar is skipped so the union stays compact.
    def self.any_alias(observed_classes : Enumerable(String)) : String
      members = SCALARS.dup
      observed_classes.each do |name|
        next if SCALARS.includes?(name)
        next if name == "Hash" || name == "Array" || name == "Object"
        members << name unless members.includes?(name)
      end

      "alias #{ANY} = #{members.join(" | ")}\n\n"
    end

    # Prepend the alias if the program references it.
    def self.inject(source : String, observed_classes : Enumerable(String)) : String
      return source unless source.includes?(ANY)
      any_alias(observed_classes) + source
    end
  end
end
