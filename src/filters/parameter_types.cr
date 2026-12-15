# Filter: infer untyped method parameters from call sites in the same program.
#
# Ruby parameters carry no types, and Crystal cannot infer an instance variable
# assigned from an untyped parameter:
#
#   class Money
#     def initialize(cents)
#       @cents = cents              # can't infer '@cents'
#     end
#   end
#   Money.new(150)
#
# The call site knows what is passed, so a constructor with a single matching
# definition can be annotated from its calls:
#
#   def initialize(cents : Int32)
#
# The evidence is conservative:
#   - only calls whose target is unambiguous (X.new, X.method, a bare call to a
#     single top-level/own-class definition);
#   - only positions with at least one syntactically inferable call argument;
#     an argument the shallow inferencer cannot type is ignored, and Crystal's
#     own type checking reports loudly if it disagrees with the restriction;
#   - unions when sites disagree, and the default value's type is included so
#     the restriction still accepts the default;
#   - no restriction when the parameter already has one, or when the call is
#     ambiguous (splat, named arguments, overloads).
#
# The restriction describes the calls visible in this translation unit; a
# method called from another file with a different type will fail to compile
# rather than misbehave, which is the loud failure this project prefers.

require "compiler/crystal/syntax"
require "./types"

module Railcar
  class ParameterTypes < Crystal::Transformer
    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      definitions = {} of String => Array(Crystal::Def)
      collector = DefinitionCollector.new(definitions)
      node.accept(collector)

      calls = CallCollector.new(definitions)
      node.accept(calls)

      annotate(definitions, calls)

      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    private def annotate(definitions : Hash(String, Array(Crystal::Def)),
                         calls : CallCollector) : Nil
      definitions.each do |key, defs|
        # Overloads and reopened definitions cannot be resolved from a name and
        # receiver alone, so leave their parameters untouched.
        next unless defs.size == 1
        definitions_of_call = calls.types[key]?
        next unless definitions_of_call
        next if calls.tainted.includes?(key)

        definition = defs.first
        # Splat/keyword layouts do not map one-to-one onto positional call
        # arguments; Crystal's own inference or observations handle those.
        next if definition.splat_index || definition.double_splat

        definition.args.each_with_index do |arg, index|
          next if arg.restriction || arg.name.empty?

          types = definitions_of_call[index]?
          next if types.nil? || types.empty?

          if default = arg.default_value
            default_type = Types.infer(default)
            next unless default_type
            types = types + [default_type]
          end

          type = types.uniq.join(" | ")
          begin
            arg.restriction = Crystal::Parser.parse(type).as(Crystal::ASTNode)
          rescue
            next
          end
        end
      end
    end

    # Qualified keys: "Name" for top-level defs, "Class#method" for instance
    # methods and "Class.method" for singleton methods.
    private class DefinitionCollector < Crystal::Visitor
      getter definitions : Hash(String, Array(Crystal::Def))
      @scope = [] of String

      def initialize(@definitions)
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::ClassDef)
        push_scope(node.name)
        true
      end

      def end_visit(node : Crystal::ClassDef)
        pop_scope(node.name)
      end

      def visit(node : Crystal::ModuleDef)
        push_scope(node.name)
        true
      end

      def end_visit(node : Crystal::ModuleDef)
        pop_scope(node.name)
      end

      def visit(node : Crystal::Def)
        key = if @scope.empty?
                node.name
              elsif node.receiver
                "#{@scope.join("::")}.#{node.name}"
              else
                "#{@scope.join("::")}##{node.name}"
              end
        (@definitions[key] ||= [] of Crystal::Def) << node
        true
      end

      private def push_scope(path : Crystal::Path) : Nil
        path.names.each { |name| @scope << name }
      end

      private def pop_scope(path : Crystal::Path) : Nil
        path.names.size.times { @scope.pop }
      end
    end

    private class CallCollector < Crystal::Visitor
      getter types = {} of String => Hash(Int32, Array(String))
      getter tainted = Set(String).new
      @scope = [] of String

      def initialize(@definitions : Hash(String, Array(Crystal::Def)))
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::ClassDef)
        push_scope(node.name)
        true
      end

      def end_visit(node : Crystal::ClassDef)
        pop_scope(node.name)
      end

      def visit(node : Crystal::ModuleDef)
        push_scope(node.name)
        true
      end

      def end_visit(node : Crystal::ModuleDef)
        pop_scope(node.name)
      end

      def visit(node : Crystal::Call)
        if key = target_key(node)
          record(key, node)
        end
        true
      end

      private def target_key(call : Crystal::Call) : String?
        obj = call.obj
        if (path = obj.as?(Crystal::Path))
          names = path.names.join("::")
          if call.name == "new"
            key = "#{names}#initialize"
            return key if @definitions.has_key?(key)
          else
            key = "#{names}.#{call.name}"
            return key if @definitions.has_key?(key)
          end
        elsif obj.nil?
          return own_or_top_key(call.name)
        elsif obj.is_a?(Crystal::Var) && obj.as(Crystal::Var).name == "self"
          unless @scope.empty?
            class_key = "#{@scope.join("::")}.#{call.name}"
            return class_key if @definitions.has_key?(class_key)
            instance_key = "#{@scope.join("::")}##{call.name}"
            return instance_key if @definitions.has_key?(instance_key)
          end
        end
        nil
      end

      private def own_or_top_key(name : String) : String?
        unless @scope.empty?
          key = "#{@scope.join("::")}##{name}"
          return key if @definitions.has_key?(key)
          key = "#{@scope.join("::")}.#{name}"
          return key if @definitions.has_key?(key)
        end
        key = name
        @definitions.has_key?(key) ? key : nil
      end

      private def record(key : String, call : Crystal::Call) : Nil
        # Splats and named arguments make positional mapping ambiguous.
        if call.args.any?(Crystal::Splat) || (call.named_args && !call.named_args.not_nil!.empty?)
          @tainted << key
          return
        end

        call.args.each_with_index do |arg, index|
          type = arg.is_a?(Crystal::Path) ? nil : Types.infer(arg)
          if type
            ((@types[key] ||= {} of Int32 => Array(String))[index] ||= [] of String) << type
          end
        end
      end

      private def push_scope(path : Crystal::Path) : Nil
        path.names.each { |name| @scope << name }
      end

      private def pop_scope(path : Crystal::Path) : Nil
        path.names.size.times { @scope.pop }
      end
    end
  end
end
