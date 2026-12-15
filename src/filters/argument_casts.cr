# Filter: cast call arguments to the types the callee actually declares.
#
# Ruby resolves argument types at runtime; Crystal does not. The recurring
# failure is a value whose inferred type is a wide union flowing into a
# parameter with a narrower one:
#
#   self.style = options.fetch(:style, {})
#     options is Hash(Symbol, <every value shape in the program>)
#     so fetch returns the whole union, including arrays
#   but style= was observed only ever receiving a Hash
#
# Ruby is fine with this because the array branch is never taken at runtime.
# Crystal rejects it at compile time.
#
# This pass inserts `.as(T)` on arguments whose callee declares a type, which
# is a runtime-checked downcast -- the same thing Ruby does silently, but
# loud when it is wrong. Every inserted cast is marked, because a cast is a
# place where the port stopped proving something.
#
# Conservative by construction:
#   - only methods defined in this program, so stdlib calls are untouched
#   - only when the name maps to a single definition, so overloads are ignored
#   - only positional arguments, and only where a restriction exists

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"
require "../generator/prelude"

module Railcar
  class ArgumentCasts < Crystal::Transformer
    @signatures = {} of String => Array(String?)
    @ambiguous = Set(String).new
    @constructors = {} of String => Array(String?)
    @ambiguous_constructors = Set(String).new
    @class_scope = [] of String
    # alias name => target method name, from generated forwarding definitions.
    @aliases = {} of String => String
    @class_signatures = {} of String => Hash(String, Array(String?))
    @class_ambiguous = {} of String => Set(String)
    @class_aliases = {} of String => Hash(String, String)
    # Generic type parameters of the enclosing class while gathering; a cast
    # target of T0 at a call site is not a real type and must not be inserted.
    @type_vars = Set(String).new
    @ivar_types = {} of String => Hash(String, String)
    # Operators and core protocol names are defined by builtin types too; a
    # program class's `def ==(other : Table)` must not cast `1 == 2` or
    # `n_cols == 0`. Their casts are only applied to explicit `self` calls.
    CORE_METHODS = Set{
      "==", "!=", "===", "<", "<=", ">", ">=", "<=>", "+", "-", "*", "/", "%",
      "<<", "[]", "[]=", "each", "to_s", "inspect", "hash", "size", "length",
      "empty?", "include?", "push", "pop", "first", "last", "map", "select",
      "reject", "fetch", "keys", "values", "merge", "dup", "clone",
    }
    @transform_scope = [] of String
    @gathered = false

    # `ASTNode#transform` calls before_transform on the root before dispatching,
    # so this sees the whole file exactly once. Gathering inside transform
    # (Expressions) missed the outer module scope whenever the file's root was
    # a single `module` node.
    def before_transform(node : Crystal::ASTNode) : Nil
      return if @gathered
      @gathered = true
      gather(node)
      # Resolve aliases after the whole tree is scanned, since the target may be
      # defined after the alias. `alias << add_row` must carry add_row's
      # signature, or calls to `<<` look unconstrained and never get a cast.
      @aliases.each do |name, target|
        next unless signature = @signatures[target]?
        next if @signatures[name]? == signature
        @signatures[name] = signature
      end
      @class_aliases.each do |klass, aliases|
        aliases.each do |name, target|
          next unless signature = @class_signatures[klass]?.try(&.[target]?)
          @class_signatures[klass][name] = signature
        end
      end
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      node.name.names.each { |part| @transform_scope << part }
      node.body = node.body.transform(self)
      node.name.names.size.times { @transform_scope.pop }
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      node.name.names.each { |part| @transform_scope << part }
      node.body = node.body.transform(self)
      node.name.names.size.times { @transform_scope.pop }
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      node.obj = node.obj.try(&.transform(self))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      # A call on a known builtin collection/string cannot be the program method
      # that happened to share its name (notably `@cells << cell` vs a class's
      # own `alias << add_cell`). Applying that signature would cast the cell to
      # the wrong type.
      return node if builtin_receiver?(node.obj)

      # An alias signature belongs to the class that declared the alias. Ruby
      # `<<` is usually Array#<< or Hash#<<; casting those arguments with a
      # table/row class's `alias << add_row` signature corrupts the element.
      # Only `self << x` (or a bare call) is unambiguously that class's alias.
      if @aliases.has_key?(node.name) && !(node.obj.nil? || self_receiver?(node.obj))
        return node
      end
      if CORE_METHODS.includes?(node.name) && !(node.obj.nil? || self_receiver?(node.obj))
        return node
      end

      # `X.new(...)` is `initialize`'s signature; the constructor itself has no
      # parameters of its own to read.
      # `X.new(...)` and `super(...)` both dispatch to an initialize; neither
      # name has a definition of its own to read.
      if node.name == "new" && (path = node.obj.as?(Crystal::Path))
        names = path.names.join("::")
        key = if @constructors.has_key?(names)
                names
              else
                @constructors.keys.find { |candidate| candidate.ends_with?("::#{names}") }
              end
        return node if key && @ambiguous_constructors.includes?(key)
        signature = key ? @constructors[key]? : nil
      elsif node.name == "super"
        # `super` dispatches to the parent initialize, which is not named here.
        return node
      elsif node.obj.nil? || self_receiver?(node.obj)
        # A call on self resolves in the enclosing class first. Two classes
        # often share method names (`alignment=` on Cell and Style) with
        # different signatures; the global table is ambiguous, the class table
        # is not.
        klass = @transform_scope.join("::")
        local = @class_signatures[klass]?
        if local && local.has_key?(node.name)
          return node if @class_ambiguous[klass]?.try(&.includes?(node.name))
          signature = local[node.name]
        else
          signature = @signatures[node.name]?
          return node if @ambiguous.includes?(node.name)
        end
      else
        signature = @signatures[node.name]?
        return node if @ambiguous.includes?(node.name)
      end
      return node unless signature

      node.args = node.args.map_with_index do |arg, index|
        restriction = signature[index]?
        next arg unless restriction
        # Already annotated and identical? Nothing to do.
        next arg if arg.is_a?(Crystal::Cast) && arg.as(Crystal::Cast).to.to_s == restriction
        # A splat cannot be cast: `(*args).as(T)` is not valid Crystal, and the
        # element type is the compiler's business anyway.
        next arg if arg.is_a?(Crystal::Splat)
        # Crystal rejects casts between different Array(T) generic instances,
        # so `[...].as(Array(union))` cannot compile. Set the literal's own
        # element type instead; it then has the callee's exact Array type.
        if (element = array_element_type(restriction, arg.is_a?(Crystal::ArrayLiteral)))
          if arg.is_a?(Crystal::ArrayLiteral)
            arg.as(Crystal::ArrayLiteral).of = Crystal::Parser.parse(element).as(Crystal::ASTNode)
            next arg
          end
          # Non-literal array expression (typically Hash#fetch returning a union
          # of Array shapes): rebuild it as Array(element) at runtime because
          # Crystal forbids casts between Array generic instantiations.
          type_node = Crystal::Parser.parse(element).as(Crystal::ASTNode)
          coerced = Crystal::Call.new(
            Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
            "__to_array",
            [arg, type_node] of Crystal::ASTNode)
          note = Notes.record("ArgumentCast", "", 0, 0)
          Notes.tag(coerced, note)
          next coerced.as(Crystal::ASTNode)
        end
        if arg.is_a?(Crystal::HashLiteral) && (kv = hash_key_value(restriction, mixed_ok: true))
          key_node = Crystal::Parser.parse(kv[0]).as(Crystal::ASTNode)
          value_node = Crystal::Parser.parse(kv[1]).as(Crystal::ASTNode)
          if arg.as(Crystal::HashLiteral).entries.empty?
            arg.as(Crystal::HashLiteral).of = Crystal::HashLiteral::Entry.new(key_node, value_node)
            next arg
          end
          coerced = Crystal::Call.new(
            Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
            "__to_hash",
            [arg, key_node, value_node] of Crystal::ASTNode)
          note = Notes.record("ArgumentCast", "", 0, 0)
          Notes.tag(coerced, note)
          next coerced.as(Crystal::ASTNode)
        elsif kv = hash_key_value(restriction)
          key_node = Crystal::Parser.parse(kv[0]).as(Crystal::ASTNode)
          value_node = Crystal::Parser.parse(kv[1]).as(Crystal::ASTNode)
          coerced = Crystal::Call.new(
            Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
            "__to_hash",
            [arg, key_node, value_node] of Crystal::ASTNode)
          note = Notes.record("ArgumentCast", "", 0, 0)
          Notes.tag(coerced, note)
          next coerced.as(Crystal::ASTNode)
        end
        # An argument whose inferred type already fits the restriction needs no
        # runtime check; casting every literal at every inferred signature just
        # adds noise and markers.
        unless arg.is_a?(Crystal::Path)
          if actual = Types.infer(arg)
            next arg if Types.covers?(restriction, actual)
          end
        end

        note = Notes.record("ArgumentCast", "", 0, 0)
        cast = Crystal::Cast.new(arg, Crystal::Parser.parse(restriction).as(Crystal::ASTNode))
        Notes.tag(cast, note)
        cast.as(Crystal::ASTNode)
      end

      node
    end

    # True when every top-level union member is a container of the given kind,
    # Nil, or Railcar::Any. Mixed unions such as Hash(...) | String can hold
    # non-container values, so a container-specific coercion would raise on
    # them instead of preserving the normal union cast path.
    private def container_only?(node : Crystal::ASTNode, kind : String) : Bool
      members = node.is_a?(Crystal::Union) ? node.as(Crystal::Union).types : [node]
      members.all? do |member|
        case member
        when Crystal::Generic
          member.name.to_s == kind
        when Crystal::Path
          text = member.to_s
          text == "Nil" || text == Railcar::Prelude::ANY
        else
          false
        end
      end
    end

    # Element type(s) of Array(...) members in a type restriction. If the
    # restriction is a union of several Array shapes, their element types are
    # joined into one union (Ruby arrays are heterogeneous).
    private def array_element_type(restriction : String, mixed_ok : Bool = false) : String?
      types = [] of String
      node = Types.parse_type(restriction)
      return nil unless node
      return nil unless mixed_ok || container_only?(node, "Array")
      collect_array_elements(node, types)
      return nil if types.empty?
      non_any = types.reject(&.== Railcar::Prelude::ANY)
      types = non_any unless non_any.empty?
      types.uniq.join(" | ")
    rescue
      nil
    end

    # Key and value type of a Hash(K, V) member in a restriction. Prefer a
    # concrete pair over Hash(Symbol, Railcar::Any) when a union contains both.
    private def hash_key_value(restriction : String, mixed_ok : Bool = false) : {String, String}?
      pairs = [] of {String, String}
      node = Types.parse_type(restriction)
      return nil unless node
      return nil unless mixed_ok || container_only?(node, "Hash")
      collect_hash_pairs(node, pairs)
      return nil if pairs.empty?
      pairs.find { |key, value| key != Railcar::Prelude::ANY && value != Railcar::Prelude::ANY } || pairs.first
    rescue
      nil
    end

    private def collect_hash_pairs(node : Crystal::ASTNode, result : Array({String, String})) : Nil
      case node
      when Crystal::Union
        node.types.each { |member| collect_hash_pairs(member, result) }
      when Crystal::Generic
        if node.name.to_s == "Hash" && node.type_vars.size == 2
          result << {node.type_vars[0].to_s, node.type_vars[1].to_s}
        end
      end
    end

    private def collect_array_elements(node : Crystal::ASTNode, result : Array(String)) : Nil
      case node
      when Crystal::Union
        node.types.each { |member| collect_array_elements(member, result) }
      when Crystal::Generic
        if node.name.to_s == "Array" && node.type_vars.size == 1
          result << node.type_vars[0].to_s
        end
      end
    end

    # The type Crystal infers for a parameter from its default value.
    private def default_type(node : Crystal::ASTNode?) : String?
      case node
      when Crystal::StringLiteral, Crystal::StringInterpolation then "String"
      when Crystal::SymbolLiteral                               then "Symbol"
      when Crystal::BoolLiteral                                 then "Bool"
      when Crystal::CharLiteral                                 then "Char"
      when Crystal::NumberLiteral
        raw = node.as(Crystal::NumberLiteral).value
        (raw.includes?('.') || raw.includes?('e') || raw.includes?('E')) ? "Float64" : "Int32"
      when Crystal::NilLiteral
        nil
      when Crystal::ArrayLiteral
        elements = node.as(Crystal::ArrayLiteral).elements.compact_map { |e| default_type(e) }.uniq
        elements.size == 1 ? "Array(#{elements.first})" : nil
      end
    end

    # Attribute macros (`property(:name)`/`setter(:name)`) are not Def nodes,
    # so their generated setters would look unconstrained to ArgumentCasts.
    # Pair them with a same-class ivar type declaration when one exists (from
    # --annotations or an explicit annotation) and register that setter
    # signature so callers get cast to the declared type.
    private def gather_property_signatures(klass : Crystal::ClassDef) : Nil
      statements = case body = klass.body
                   when Crystal::Expressions then body.expressions
                   else                           [body]
                   end
      ivar_types = {} of String => String
      statements.each do |statement|
        next unless statement.is_a?(Crystal::TypeDeclaration)
        target = statement.as(Crystal::TypeDeclaration).var
        if target.is_a?(Crystal::InstanceVar)
          ivar_types[target.as(Crystal::InstanceVar).name.lchop('@')] =
            statement.as(Crystal::TypeDeclaration).declared_type.to_s
        end
      end

      @ivar_types[@class_scope.join("::")] = ivar_types

      statements.each do |statement|
        next unless statement.is_a?(Crystal::Call)
        call = statement.as(Crystal::Call)
        next unless call.obj.nil? && call.name.in?("property", "setter", "getter")
        call.args.each do |arg|
          name = case arg
                 when Crystal::SymbolLiteral
                   arg.value.lchop(':')
                 when Crystal::TypeDeclaration
                   var = arg.var
                   var.is_a?(Crystal::Var) ? var.as(Crystal::Var).name : nil
                 when Crystal::Var
                   arg.name
                 end
          next unless name
          type = ivar_types[name]?
          next unless type
          if call.name == "property" || call.name == "setter"
            register_signature("#{name}=", [type] of String?)
          end
        end
      end
    end

    private def self_receiver?(receiver : Crystal::ASTNode?) : Bool
      case receiver
      when Crystal::Self
        true
      when Crystal::Var
        receiver.as(Crystal::Var).name == "self"
      else
        false
      end
    end

    private def builtin_receiver?(receiver : Crystal::ASTNode?) : Bool
      case receiver
      when Crystal::ArrayLiteral, Crystal::HashLiteral, Crystal::StringLiteral,
           Crystal::NumberLiteral, Crystal::SymbolLiteral, Crystal::RegexLiteral
        true
      when Crystal::InstanceVar
        klass = @transform_scope.join("::")
        name = receiver.as(Crystal::InstanceVar).name
        ivars = @ivar_types[klass]?
        type = ivars.try(&.[name]?) || ivars.try(&.[name.lchop('@')]?)
        type ? builtin_type?(type) : false
      else
        false
      end
    end

    private def builtin_type?(type : String) : Bool
      type.starts_with?("Array(") || type.starts_with?("Hash(") ||
        type == "String" || type == "Symbol" || type == "Int32" ||
        type == "Int64" || type == "Float64" || type == "Bool" || type == "Char"
    end

    private def register_signature(name : String, signature : Array(String?)) : Nil
      if @signatures.has_key?(name)
        @ambiguous << name if @signatures[name] != signature
      else
        @signatures[name] = signature
      end
      return if @class_scope.empty?
      klass = @class_scope.join("::")
      local = (@class_signatures[klass] ||= {} of String => Array(String?))
      if local.has_key?(name)
        if local[name] != signature
          (@class_ambiguous[klass] ||= Set(String).new) << name
        end
      else
        local[name] = signature
      end
    end

    # The method a forwarding definition delegates to.
    private def forwarded_target(node : Crystal::ASTNode) : String?
      case node
      when Crystal::Call
        body = node.as(Crystal::Call)
        return body.name if body.obj.nil? && body.args.size == 1 &&
                            body.args[0].is_a?(Crystal::Splat)
      when Crystal::Expressions
        expressions = node.as(Crystal::Expressions).expressions
        return forwarded_target(expressions.last) unless expressions.empty?
      end
      nil
    end

    # name => positional parameter restrictions, from definitions in this program.
    private def gather(node : Crystal::ASTNode?) : Nil
      return unless node

      case node
      when Crystal::Def
        # Forwarding definitions generated from `alias` have a single splat and
        # no real signature; counting them would make the target ambiguous and
        # disable casting for the method that needs it.
        if node.args.size == 1 && node.args[0].name == "args"
          if target = forwarded_target(node.body)
            @aliases[node.name] = target
            unless @class_scope.empty?
              klass = @class_scope.join("::")
              (@class_aliases[klass] ||= {} of String => String)[node.name] = target
            end
          end
          gather(node.body)
          return
        end

        # A parameter with no explicit restriction still has a type when it has
        # a default value: Crystal infers it from that literal. Reading only
        # restrictions missed `def initialize(indent = 0)`, so callers passing a
        # union were never narrowed to Int32.
        signature = node.args.map do |arg|
          restriction = arg.restriction.try(&.to_s)
          if restriction
            restriction = nil if @type_vars.includes?(restriction) || restriction == "self"
          end
          restriction || default_type(arg.default_value)
        end
        if node.name == "initialize" && !@class_scope.empty?
          key = @class_scope.join("::")
          if @constructors.has_key?(key)
            @ambiguous_constructors << key if @constructors[key] != signature
          else
            @constructors[key] = signature
          end
        end
        # Two definitions with the same name: overload resolution is the
        # compiler's job, so casts would be a guess. Leave it alone.
        register_signature(node.name, signature)
        gather(node.body)
      when Crystal::Expressions
        node.expressions.each { |e| gather(e) }
      when Crystal::ClassDef
        outer = @type_vars
        @type_vars = outer + (node.type_vars || [] of String).to_set
        node.name.names.each { |part| @class_scope << part }
        gather_property_signatures(node)
        gather(node.body)
        node.name.names.size.times { @class_scope.pop }
        @type_vars = outer
      when Crystal::ModuleDef
        node.name.names.each { |part| @class_scope << part }
        gather(node.body)
        node.name.names.size.times { @class_scope.pop }
      when Crystal::Call
        # A `record(Type(T0, T1), ...)` macro's block declares methods using
        # its generic type parameters; they are type variables, not cast
        # targets, just like ClassDef#type_vars.
        if node.name == "record" && (generic = node.args.first?).is_a?(Crystal::Generic)
          outer = @type_vars
          vars = generic.as(Crystal::Generic).type_vars.map(&.to_s)
          @type_vars = outer + vars.to_set
          gather(node.block.try(&.body))
          @type_vars = outer
        else
          gather(node.block.try(&.body))
        end
      end
    end
  end
end
