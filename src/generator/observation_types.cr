# Loads runtime type observations and turns them into Crystal type annotations.
#
# Ruby parameters carry no types, so a signature like `def initialize(options)`
# is unportable until something says what `options` is. Static inference cannot
# answer that: the type only exists at the call sites. The answer comes from
# running the code and recording what each parameter actually received, which is
# what tools/observe.rb produces:
#
#   { "Terminal::Table": { "initialize": { "options": {
#       "type": { "class": "Hash", "keys": ["Symbol"], "values": ["String"] },
#       "observations": 12 } } } }
#
# This maps that onto Crystal type expressions. Two rules matter:
#
#   - A union is the honest answer for a parameter that received several types,
#     and Crystal expresses unions natively.
#   - A bare "Hash" or "Array" means the observer bottomed out at its depth
#     limit. It cannot be written in Crystal at all, so it is dropped rather
#     than guessed; if nothing is left, the parameter stays untyped.

require "json"

module Railcar
  class ObservationTypes
    # {"Class#method" => {"param" => "Crystal type expression"}}
    getter types : Hash(String, Hash(String, String))

    # Method name => observed return type. Keyed by name alone because the
    # receiver's type is often unknown, and a name is still useful evidence.
    getter returns : Hash(String, String)

    # Every non-scalar class the run produced, used to build the Any union.
    getter observed_classes = Set(String).new

    # Name of the fallback type used when a container has no element evidence.
    #
    # It has to be a closed union: Crystal arrays and hashes are invariant, so
    # `Array(Int32)` is not an `Array(Any)` and a recursive alias is rejected.
    # `Object` cannot be a generic argument either. A union of what was actually
    # observed is the only thing that both compiles and stays honest.
    ANY = "Railcar::Any"

    # Did any produced type fall back to Any?
    getter used_any = false

    def self.load(path : String) : ObservationTypes
      new(JSON.parse(File.read(path)))
    end

    # Two classes can define a method of the same name with different return
    # types; the union is the honest answer when the receiver is unknown.
    private def merge(name : String, a : String, b : String) : String
      return a if a == b
      parts = (a.split(" | ") + b.split(" | ")).uniq
      parts.join(" | ")
    end

    def initialize(@raw : JSON::Any)
      @types = {} of String => Hash(String, String)
      @returns = {} of String => String

      @raw.as_h.each do |class_name, methods|
        methods.as_h.each do |method_name, data|
          params = data.as_h["params"]?.try(&.as_h?)
          returns = data.as_h["returns"]?.try(&.as_h?)

          if returns
            if raw_type = returns["type"]?
              if type = crystal_type(raw_type)
                existing = @returns[method_name]?
                @returns[method_name] = existing ? merge(method_name, existing, type) : type
              end
            end
          end

          next unless params
          converted = {} of String => String
          params.each do |param_name, info|
            next unless raw_type = info.as_h["type"]?
            if type = crystal_type(raw_type)
              converted[param_name] = type
            end
          end
          next if converted.empty?
          @types["#{class_name}##{method_name}"] = converted
        end
      end
    end

    def [](class_name : String, method_name : String) : Hash(String, String)?
      @types["#{class_name}##{method_name}"]?
    end

    # The first declared parameter's observed type. Used for attribute writers,
    # where the interesting fact is simply what callers pass in.
    def first_param_type(class_name : String, method_name : String) : String?
      self[class_name, method_name].try(&.values.first?)
    end

    def empty? : Bool
      @types.empty?
    end

    # Convert one observation descriptor into a Crystal type expression, or nil
    # when it has no Crystal equivalent.
    def crystal_type(node : JSON::Any) : String?
      if text = node.as_s?
        # A bare container means the observer saw only empty collections, so
        # there is no key or value evidence. Fall back rather than guess.
        case text
        when "Hash"
          @used_any = true
          return "Hash(Symbol, #{ANY})"
        when "Array"
          @used_any = true
          return "Array(#{ANY})"
        else
          return scalar_type(text)
        end
      end

      if items = node.as_a?
        return container_union(items)
      end

      if hash = node.as_h?
        # Type sources other than runtime observation (RBS, Sorbet/Tapioca
        # RBIs, YARD) already know the Crystal spelling of the type. Accept it
        # directly and record the class names it mentions so Railcar::Any can
        # cover them.
        if raw = hash["crystal"]?.try(&.as_s?)
          register_classes(raw)
          return raw
        end
        case hash["class"]?.try(&.as_s?)
        when "Hash"
          keys = hash["keys"]?.try(&.as_a?) || ([] of JSON::Any)
          values = hash["values"]?.try(&.as_a?) || ([] of JSON::Any)
          key_type = union(keys.compact_map { |k| crystal_type(k) })
          value_type = union(values.compact_map { |v| crystal_type(v) })
          return (key_type && value_type) ? "Hash(#{key_type}, #{value_type})" : nil
        when "Array"
          return nil unless elements = hash["elements"]?.try(&.as_a?)
          inner = union(elements.compact_map { |e| crystal_type(e) })
          return inner ? "Array(#{inner})" : nil
        when "Set"
          return nil unless elements = hash["elements"]?.try(&.as_a?)
          inner = union(elements.compact_map { |e| crystal_type(e) })
          return nil unless inner
          type = "Set(#{inner})"
          @observed_classes << type
          return type
        when "Range"
          return nil unless begin_node = hash["begin"]?
          return nil unless end_node = hash["end"]?
          begin_type = crystal_type(begin_node)
          end_type = crystal_type(end_node)
          return nil unless begin_type && end_type
          type = "Range(#{begin_type}, #{end_type})"
          @observed_classes << type
          return type
        else
          return nil
        end
      end

      nil
    end

    # A parameter observed receiving several Hashes should become one
    # Hash(Symbol, Int32 | String), not Hash(Symbol, Int32) | Hash(Symbol, String).
    # Both are true, but only the first is usable: the union inside the type
    # arguments captures "these are the values it holds".
    def container_union(items : Array(JSON::Any)) : String?
      hashes = items.select { |i| i.as_h?.try { |h| h["class"]?.try(&.as_s?) == "Hash" } }
      arrays = items.select { |i| i.as_h?.try { |h| h["class"]?.try(&.as_s?) == "Array" } }
      sets = items.select { |i| i.as_h?.try { |h| h["class"]?.try(&.as_s?) == "Set" } }
      others = items - hashes - arrays - sets
      # An observation of just an empty `{}`/`[]` produced the bare "Hash"/
      # "Array" marker, which has no key/element evidence. When the same
      # parameter also received a concrete container shape, adding a separate
      # Hash(Symbol, Any) union member only breaks callers with invariant Hash
      # arguments; the concrete shape already describes the container.
      others = others.reject do |item|
        text = item.as_s?
        (text == "Hash" && !hashes.empty?) || (text == "Array" && !arrays.empty?)
      end

      parts = [] of String

      unless hashes.empty?
        keys = [] of String
        values = [] of String
        hashes.each do |h|
          hash = h.as_h
          (hash["keys"]?.try(&.as_a?) || ([] of JSON::Any)).each do |k|
            crystal_type(k).try { |t| keys << t }
          end
          (hash["values"]?.try(&.as_a?) || ([] of JSON::Any)).each do |v|
            crystal_type(v).try { |t| values << t }
          end
        end
        key_type = union(keys)
        value_type = union(values)
        parts << "Hash(#{key_type}, #{value_type})" if key_type && value_type
      end

      unless arrays.empty?
        elements = [] of String
        arrays.each do |a|
          (a.as_h["elements"]?.try(&.as_a?) || ([] of JSON::Any)).each do |e|
            crystal_type(e).try { |t| elements << t }
          end
        end
        inner = union(elements)
        parts << "Array(#{inner})" if inner
      end

      unless sets.empty?
        elements = [] of String
        sets.each do |s|
          (s.as_h["elements"]?.try(&.as_a?) || ([] of JSON::Any)).each do |e|
            crystal_type(e).try { |t| elements << t }
          end
        end
        inner = union(elements)
        parts << "Set(#{inner})" if inner
      end

      others.each { |o| crystal_type(o).try { |t| parts << t } }

      union(parts)
    end

    # Crystal names that do not need to appear in the Any union.
    BUILTIN_TYPES = %w[String Symbol Int32 Int64 Int128 UInt8 UInt16 UInt32 UInt64
      Float32 Float64 Bool Nil Char Array Hash Tuple Set Range Regex Class Module
      Object Reference Value Proc Slice StaticArray Bytes Exception Bool
      Railcar Any NoReturn].to_set

    # Extract class names from a Crystal type expression authored by a type
    # tool, so an erased Any union still includes them.
    private def register_classes(type : String) : Nil
      type.scan(/[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*/).each do |match|
        name = match.to_s
        next if BUILTIN_TYPES.includes?(name)
        next if name.starts_with?("Railcar::")
        next if name.size == 1 # generic type variable, not a class
        @observed_classes << name
      end
    end

    private def union(types : Array(String)) : String?
      unique = types.uniq
      return nil if unique.empty?
      unique.size == 1 ? unique.first : unique.join(" | ")
    end

    # Ruby class names that have a fixed Crystal spelling.
    SCALARS = {
      "String"     => "String",
      "Symbol"     => "Symbol",
      "Integer"    => "Int32",
      "Float"      => "Float64",
      "TrueClass"  => "Bool",
      "FalseClass" => "Bool",
      "NilClass"   => "Nil",
    }

    # Ruby classes whose Crystal spellings are generic and cannot be used bare
    # in a union. Range and Set are observed with their element shapes; older
    # observation files that only recorded the class name drop the evidence
    # rather than producing an invalid `Range(B, E)` union member.
    BARE_GENERICS = Set{"Hash", "Array", "Range", "Set", "Enumerator",
                        "MatchData", "Proc", "Method", "UnboundMethod", "Numeric"}

    private def scalar_type(name : String) : String?
      return SCALARS[name]? if SCALARS.has_key?(name)
      return nil if BARE_GENERICS.includes?(name)
      @observed_classes << name
      name
    end
  end
end
