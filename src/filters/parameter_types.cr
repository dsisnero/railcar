# Filter: infer untyped method parameters and return types in a bounded
# whole-program fixpoint.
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
# definition can be annotated from its calls. Chained code needs more than one
# pass: a call to a helper whose return type is not obvious can only be typed
# after that helper's return type is harvested, and a receiver returned by a
# helper then resolves the next call site. This pass records parameter and
# return types in a small fixpoint:
#
#   1. seed parameter types from explicit restrictions, observations and
#      default literals
#   2. infer local and instance-variable types, then collect call-site argument
#      types (resolving locals and constructor/helper return types)
#   3. unify argument types into each callee's parameters and harvest return
#      types from method tails
#   4. rebuild the tables from scratch each round until the signature
#      fingerprint stabilizes (capped), then run one final pass
#
# Kept conservative:
#   - only calls whose target is unambiguous (X.new, X.method, a receiver with
#     a known class type, bare/self calls to a unique own-class or top-level
#     definition);
#   - overloads and splat/named-argument calls are skipped;
#   - existing restrictions and observations are never overwritten;
#   - unknown arguments do not veto inference from known sites, because Crystal
#     reports loudly if the unknown argument disagrees with the restriction;
#   - carried types are bounded (depth/nodes); over the bound stays Unknown,
#     never a guess, and inference never emits `Railcar::Any`.
#
# The restriction describes the calls visible in this translation unit; a
# method called from another file with a different type will fail to compile
# rather than misbehave, which is the loud failure this project prefers.

require "compiler/crystal/syntax"
require "./types"

module Railcar
  class ParameterTypes < Crystal::Transformer
    MAX_ROUNDS = 8

    @scanned = false

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      unless @scanned
        @scanned = true
        run(node)
      end
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    private def run(root : Crystal::ASTNode) : Nil
      definitions = {} of String => Array(Crystal::Def)
      collector = DefinitionCollector.new(definitions)
      root.accept(collector)
      return if definitions.empty?

      param_types = {} of String => Hash(Int32, String)
      return_types = {} of String => String
      ivar_types = {} of String => Hash(String, String)
      previous_fingerprint = ""

      MAX_ROUNDS.times do
        effective = effective_params(definitions, param_types)
        typer = Typer.new(definitions, return_types, ivar_types)
        envs = build_envs(definitions, effective, typer)
        ivar_types = infer_ivars(definitions, envs, typer)
        typer = Typer.new(definitions, return_types, ivar_types)
        envs = build_envs(definitions, effective, typer)

        root_env = build_root_env(root, typer)
        calls = CallCollector.new(definitions, typer, envs, root_env)
        root.accept(calls)

        param_types = unify_params(definitions, calls)
        return_types = harvest_returns(definitions, envs, typer)
        fingerprint = signature_fingerprint(param_types, return_types)
        break if fingerprint == previous_fingerprint
        previous_fingerprint = fingerprint
      end

      # One final pass after the loop so the tables applied below are not a
      # round behind the converged bodies.
      effective = effective_params(definitions, param_types)
      typer = Typer.new(definitions, return_types, ivar_types)
      envs = build_envs(definitions, effective, typer)
      ivar_types = infer_ivars(definitions, envs, typer)
      typer = Typer.new(definitions, return_types, ivar_types)
      envs = build_envs(definitions, effective, typer)
      root_env = build_root_env(root, typer)
      calls = CallCollector.new(definitions, typer, envs, root_env)
      root.accept(calls)
      param_types = unify_params(definitions, calls)
      _final_returns = harvest_returns(definitions, envs, typer)

      apply_restrictions(definitions, param_types)
    end

    private def apply_restrictions(definitions : Hash(String, Array(Crystal::Def)),
                                   param_types : Hash(String, Hash(Int32, String))) : Nil
      definitions.each do |key, defs|
        next unless defs.size == 1
        definition = defs.first
        next if definition.splat_index || definition.double_splat
        types_by_index = param_types[key]?
        next unless types_by_index

        definition.args.each_with_index do |arg, index|
          next if arg.restriction || arg.name.empty?
          type = types_by_index[index]?
          next unless type

          if default = arg.default_value
            default_type = Types.infer(default)
            next unless default_type
            type = Types.union([type, default_type])
            next unless type
          end

          bounded = Types.bounded(type)
          next unless bounded

          begin
            arg.restriction = Crystal::Parser.parse(bounded).as(Crystal::ASTNode)
          rescue
            next
          end
        end
      end
    end

    private def effective_params(definitions : Hash(String, Array(Crystal::Def)),
                                 param_types : Hash(String, Hash(Int32, String))) : Hash(String, Hash(Int32, String))
      result = {} of String => Hash(Int32, String)
      definitions.each do |key, defs|
        next unless defs.size == 1
        definition = defs.first
        next if definition.splat_index || definition.double_splat

        definition.args.each_with_index do |arg, index|
          next if arg.name.empty?
          types = [] of String
          if restriction = arg.restriction
            types << restriction.to_s
          end
          if inferred = param_types[key]?.try(&.[index]?)
            types << inferred
          end
          if default = arg.default_value
            if default_type = Types.infer(default)
              types << default_type
            end
          end
          type = Types.union(types)
          next unless type
          bounded = Types.bounded(type)
          next unless bounded
          (result[key] ||= {} of Int32 => String)[index] = bounded
        end
      end
      result
    end

    private def build_envs(definitions : Hash(String, Array(Crystal::Def)),
                           effective : Hash(String, Hash(Int32, String)),
                           typer : Typer) : Hash(UInt64, Hash(String, String))
      envs = {} of UInt64 => Hash(String, String)
      definitions.each do |key, defs|
        next unless defs.size == 1
        definition = defs.first
        env = {} of String => String
        definition.args.each_with_index do |arg, index|
          next if arg.name.empty?
          if type = effective[key]?.try(&.[index]?)
            env[arg.name] = type
          end
        end

        finder = VarAssignmentCollector.new
        definition.body.try(&.accept(finder))
        scope = scope_for(key)
        3.times do
          changed = false
          finder.assignments.each do |assignment|
            outcome = typer.type_of(assignment.value, env, scope)
            next unless outcome.known?
            type = Types.bounded(outcome.type.not_nil!)
            next unless type
            merged = env[assignment.name]? ? Types.union([env[assignment.name], type]) : type
            next unless merged
            bounded = Types.bounded(merged)
            next unless bounded
            if env[assignment.name]? != bounded
              env[assignment.name] = bounded
              changed = true
            end
          end
          break unless changed
        end
        envs[definition.object_id] = env
      end
      envs
    end

    private def build_root_env(root : Crystal::ASTNode, typer : Typer) : Hash(String, String)
      env = {} of String => String
      finder = VarAssignmentCollector.new
      root.accept(finder)
      3.times do
        changed = false
        finder.assignments.each do |assignment|
          outcome = typer.type_of(assignment.value, env, "")
          next unless outcome.known?
          type = Types.bounded(outcome.type.not_nil!)
          next unless type
          merged = env[assignment.name]? ? Types.union([env[assignment.name], type]) : type
          next unless merged
          bounded = Types.bounded(merged)
          next unless bounded
          if env[assignment.name]? != bounded
            env[assignment.name] = bounded
            changed = true
          end
        end
        break unless changed
      end
      env
    end

    private def infer_ivars(definitions : Hash(String, Array(Crystal::Def)),
                            envs : Hash(UInt64, Hash(String, String)),
                            typer : Typer) : Hash(String, Hash(String, String))
      result = {} of String => Hash(String, String)
      definitions.each do |key, defs|
        next unless defs.size == 1
        definition = defs.first
        scope = scope_for(key)
        next if scope.empty?
        env = envs[definition.object_id]?
        next unless env

        finder = IvarAssignmentCollector.new
        definition.body.try(&.accept(finder))
        finder.assignments.each do |assignment|
          outcome = typer.type_of(assignment.value, env, scope)
          next unless outcome.known?
          type = Types.bounded(outcome.type.not_nil!)
          next unless type
          existing = result[scope]?.try(&.[assignment.name]?)
          merged = existing ? Types.union([existing, type]) : type
          next unless merged
          bounded = Types.bounded(merged)
          next unless bounded
          (result[scope] ||= {} of String => String)[assignment.name] = bounded
        end
      end
      result
    end

    private def unify_params(definitions : Hash(String, Array(Crystal::Def)),
                             calls : CallCollector) : Hash(String, Hash(Int32, String))
      result = {} of String => Hash(Int32, String)
      calls.types.each do |key, by_index|
        defs = definitions[key]?
        next unless defs && defs.size == 1
        next if calls.tainted.includes?(key)
        definition = defs.first
        next if definition.splat_index || definition.double_splat

        by_index.each do |index, types|
          next if index >= definition.args.size
          arg = definition.args[index]
          next if arg.restriction || arg.name.empty?
          if default = arg.default_value
            default_type = Types.infer(default)
            next unless default_type
            types = types + [default_type]
          end
          type = Types.union(types)
          next unless type
          bounded = Types.bounded(type)
          next unless bounded
          (result[key] ||= {} of Int32 => String)[index] = bounded
        end
      end
      result
    end

    private def harvest_returns(definitions : Hash(String, Array(Crystal::Def)),
                                envs : Hash(UInt64, Hash(String, String)),
                                typer : Typer) : Hash(String, String)
      result = {} of String => String
      definitions.each do |key, defs|
        next if key.ends_with?("#initialize") || key.ends_with?(".initialize")
        next unless defs.size == 1
        definition = defs.first
        env = envs[definition.object_id]?
        next unless env
        outcome = typer.type_of(definition.body, env, scope_for(key))
        next unless outcome.known?
        type = Types.bounded(outcome.type.not_nil!)
        next unless type
        result[key] = type
      end
      result
    end

    private def signature_fingerprint(params : Hash(String, Hash(Int32, String)),
                                      returns : Hash(String, String)) : String
      param_fp = params.keys.sort.map do |key|
        entries = params[key].keys.sort.map { |index| "#{index}:#{params[key][index]}" }
        "#{key}=#{entries.join(",")}"
      end.join(";")
      return_fp = returns.keys.sort.map { |key| "#{key}=#{returns[key]}" }.join(";")
      "#{param_fp}||#{return_fp}"
    end

    private def scope_for(key : String) : String
      if index = key.rindex('#')
        key[0...index]
      elsif index = key.rindex('.')
        key[0...index]
      else
        ""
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

    private record VarAssignment, name : String, value : Crystal::ASTNode

    private class VarAssignmentCollector < Crystal::Visitor
      getter assignments = [] of VarAssignment

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Def)
        false
      end

      def visit(node : Crystal::ClassDef)
        false
      end

      def visit(node : Crystal::ModuleDef)
        false
      end

      def visit(node : Crystal::Assign)
        target = node.target
        if target.is_a?(Crystal::Var)
          @assignments << VarAssignment.new(target.as(Crystal::Var).name, node.value)
        end
        true
      end
    end

    private class IvarAssignmentCollector < Crystal::Visitor
      getter assignments = [] of VarAssignment

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Def)
        false
      end

      def visit(node : Crystal::ClassDef)
        false
      end

      def visit(node : Crystal::ModuleDef)
        false
      end

      def visit(node : Crystal::Assign)
        target = node.target
        if target.is_a?(Crystal::InstanceVar)
          @assignments << VarAssignment.new(target.as(Crystal::InstanceVar).name, node.value)
        end
        true
      end
    end

    private class Typer
      def initialize(@definitions : Hash(String, Array(Crystal::Def)),
                     @return_types : Hash(String, String),
                     @ivar_types : Hash(String, Hash(String, String)))
      end

      def type_of(node : Crystal::ASTNode?, env : Hash(String, String), scope : String) : Types::Outcome
        return Types::Outcome.unknown unless node

        case node
        when Crystal::Var
          if type = env[node.name]?
            Types::Outcome.known(type)
          else
            Types::Outcome.unknown
          end
        when Crystal::InstanceVar
          if type = @ivar_types[scope]?.try(&.[node.name]?)
            Types::Outcome.known(type)
          else
            Types::Outcome.unknown
          end
        when Crystal::Assign
          type_of(node.value, env, scope)
        when Crystal::Expressions
          return Types::Outcome.unknown if node.expressions.empty?
          type_of(node.expressions.last, env, scope)
        when Crystal::If, Crystal::Unless
          yes = type_of(node.then, env, scope)
          else_node = node.else
          no = else_node.nil? || else_node.is_a?(Crystal::Nop) ? Types::Outcome.known("Nil") : type_of(else_node, env, scope)
          Types.combine([yes, no])
        when Crystal::Case
          branches = node.whens.map { |w| type_of(w.body, env, scope) }
          else_node = node.else
          branches << (else_node.nil? ? Types::Outcome.known("Nil") : type_of(else_node, env, scope))
          Types.combine(branches)
        when Crystal::ExceptionHandler
          branches = [] of Types::Outcome
          branches << type_of(node.body, env, scope)
          node.rescues.try &.each { |r| branches << type_of(r.body, env, scope) }
          branches << type_of(node.else, env, scope) if node.else
          Types.combine(branches)
        when Crystal::Return, Crystal::Break, Crystal::Next
          Types::Outcome.bottom
        when Crystal::Call
          type_of_call(node, env, scope)
        when Crystal::StringInterpolation
          Types::Outcome.known("String")
        when Crystal::ArrayLiteral
          elements = node.elements.map { |e| type_of(e, env, scope) }
          return Types::Outcome.unknown if elements.empty?
          return Types::Outcome.unknown if elements.any?(&.unknown?)
          types = elements.select(&.known?).compact_map(&.type)
          return Types::Outcome.unknown if types.empty?
          union = Types.union(types)
          union ? Types::Outcome.known("Array(#{union})") : Types::Outcome.unknown
        when Crystal::And, Crystal::Or
          Types.combine([type_of(node.left, env, scope), type_of(node.right, env, scope)])
        else
          if type = Types.infer(node)
            Types::Outcome.known(type)
          else
            Types::Outcome.unknown
          end
        end
      end

      def known_type(node : Crystal::ASTNode?, env : Hash(String, String), scope : String) : String?
        outcome = type_of(node, env, scope)
        outcome.known? ? outcome.type : nil
      end

      def resolve_call_key(call : Crystal::Call, env : Hash(String, String), scope : String) : String?
        obj = call.obj
        if obj.nil?
          own_or_top_key(call.name, scope)
        elsif obj.is_a?(Crystal::Var) && obj.as(Crystal::Var).name == "self"
          self_key(call.name, scope)
        elsif obj.is_a?(Crystal::Path)
          names = obj.as(Crystal::Path).names.join("::")
          key = call.name == "new" ? "#{names}#initialize" : "#{names}.#{call.name}"
          @definitions.has_key?(key) ? key : nil
        else
          outcome = type_of(obj, env, scope)
          return nil unless outcome.known?
          receiver = outcome.type.not_nil!
          return nil if receiver.includes?(" | ")
          key = call.name == "new" ? "#{receiver}#initialize" : "#{receiver}##{call.name}"
          @definitions.has_key?(key) ? key : nil
        end
      end

      private def type_of_call(call : Crystal::Call, env : Hash(String, String), scope : String) : Types::Outcome
        obj = call.obj
        if call.name.in?("raise", "fail") &&
           (obj.nil? || (obj.is_a?(Crystal::Var) && obj.as(Crystal::Var).name == "self"))
          return Types::Outcome.bottom
        end

        if call.name == "new"
          if path = obj.as?(Crystal::Path)
            return Types::Outcome.known(path.names.last)
          elsif outcome = type_of(obj, env, scope)
            return outcome if outcome.known?
          end
        end

        if key = resolve_call_key(call, env, scope)
          if type = @return_types[key]?
            return Types::Outcome.known(type)
          end
        end

        case call.name
        when "to_s"             then Types::Outcome.known("String")
        when "to_i"             then Types::Outcome.known("Int32")
        when "to_f"             then Types::Outcome.known("Float64")
        when "to_sym", "intern" then Types::Outcome.known("Symbol")
        when "abs", "round", "ceil", "floor"
          type_of(obj, env, scope)
        when "+", "-", "*", "/", "%", "**"
          operands = [] of Crystal::ASTNode
          operands << obj.not_nil! if obj
          operands.concat(call.args)
          outcomes = operands.map { |operand| type_of(operand, env, scope) }
          return Types::Outcome.unknown if outcomes.any?(&.unknown?)
          types = outcomes.compact_map(&.type)
          if call.name.in?("+", "*", "%") && types.includes?("String")
            return Types::Outcome.known("String")
          end
          if types.any? { |t| t == "Float64" }
            Types::Outcome.known("Float64")
          elsif types.all? { |t| integer_type?(t) }
            Types::Outcome.known("Int32")
          else
            Types::Outcome.unknown
          end
        else
          if Types::STRING_PRESERVING.includes?(call.name) && (receiver = obj)
            outcome = type_of(receiver, env, scope)
            if outcome.known? && outcome.type == "String"
              return Types::Outcome.known("String")
            end
          end
          Types::Outcome.unknown
        end
      end

      private def integer_type?(type : String) : Bool
        type.in?("Int8", "Int16", "Int32", "Int64", "Int128",
          "UInt8", "UInt16", "UInt32", "UInt64", "UInt128")
      end

      private def own_or_top_key(name : String, scope : String) : String?
        unless scope.empty?
          key = "#{scope}##{name}"
          return key if @definitions.has_key?(key)
          key = "#{scope}.#{name}"
          return key if @definitions.has_key?(key)
        end
        @definitions.has_key?(name) ? name : nil
      end

      private def self_key(name : String, scope : String) : String?
        return nil if scope.empty?
        key = "#{scope}.#{name}"
        return key if @definitions.has_key?(key)
        key = "#{scope}##{name}"
        @definitions.has_key?(key) ? key : nil
      end
    end

    private class CallCollector < Crystal::Visitor
      getter types = {} of String => Hash(Int32, Array(String))
      getter tainted = Set(String).new
      @scope = [] of String
      @env_stack = [] of Hash(String, String)

      def initialize(@definitions : Hash(String, Array(Crystal::Def)),
                     @typer : Typer,
                     @envs : Hash(UInt64, Hash(String, String)),
                     root_env : Hash(String, String))
        @env_stack << root_env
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
        env = @envs[node.object_id]? || @env_stack.last? || {} of String => String
        @env_stack << env
        true
      end

      def end_visit(node : Crystal::Def)
        @env_stack.pop
      end

      def visit(node : Crystal::Call)
        env = @env_stack.last? || {} of String => String
        scope = @scope.join("::")
        if key = @typer.resolve_call_key(node, env, scope)
          record(key, node, env, scope)
        end
        true
      end

      private def record(key : String, call : Crystal::Call,
                         env : Hash(String, String), scope : String) : Nil
        if call.args.any?(Crystal::Splat) || (call.named_args && !call.named_args.not_nil!.empty?)
          @tainted << key
          return
        end

        call.args.each_with_index do |arg, index|
          next if arg.is_a?(Crystal::Path)
          type = @typer.known_type(arg, env, scope)
          next unless type
          bounded = Types.bounded(type)
          next unless bounded
          ((@types[key] ||= {} of Int32 => Array(String))[index] ||= [] of String) << bounded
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
