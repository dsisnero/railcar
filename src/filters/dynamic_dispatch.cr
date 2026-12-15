# Filter: lower Ruby's dynamic method dispatch to static cases where the
# candidate methods can be enumerated.
#
# Ruby's `send` / `__send__` / `public_send` dispatches on a runtime method
# name. Crystal has no runtime method table, but many real uses are bounded:
#
#   __send__ "#{attr}=", value          # a setter on self
#   val.public_send(lookup[position], n) # methods named in a literal Hash
#
# On self, every instance method declared in the enclosing class is a candidate
# (arity-filtered), so the call becomes a `case name.to_s` over direct setter
# calls. On another receiver, candidate names come from literal values in a
# local Hash assignment. A literal method name is simply a direct call.
#
# Calls whose candidates cannot be enumerated are left as-is and marked
# DynamicDispatch for UnsupportedStubs to contain.

require "compiler/crystal/syntax"
require "../generator/translation_notes"

module Railcar
  class DynamicDispatch < Crystal::Transformer
    DYNAMIC_NAMES = %w[send __send__ public_send]

    record Arity, min : Int32, max : Int32

    class Scope
      getter instance_methods = {} of String => Arity
      getter singleton_methods = {} of String => Arity
    end

    @class_stack = [] of Scope
    @singleton_stack = [] of Bool
    @hash_liters_stack = [] of Hash(String, Array(String))
    @class_paths = [] of Array(String)
    @scanned = false
    @suffix_stack = [] of Hash(String, String)
    @sent_names = Set(String).new
    @prepared = false

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      unless @prepared
        @prepared = true
        scan_classes(node)
        collect_sent_names(node)
        unless @sent_names.empty?
          node = ExposeSentMethods.new(@sent_names).transform(node).as(Crystal::Expressions)
        end
      end
      scan_classes(node)
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    # Ruby's `send(:private_method)` can call a private method; once lowered to
    # a direct call Crystal rejects the explicit receiver. Collect the names
    # sent literally so their definitions can be made public.
    private def collect_sent_names(node : Crystal::ASTNode) : Nil
      finder = LiteralSendNames.new(@sent_names)
      node.accept(finder)
    end

    private class LiteralSendNames < Crystal::Visitor
      def initialize(@names : Set(String))
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Call)
        if DYNAMIC_NAMES.includes?(node.name) && !node.args.empty?
          first = node.args[0]
          case first
          when Crystal::SymbolLiteral
            @names << first.value.lchop(':')
          when Crystal::StringLiteral
            @names << first.value
          end
        end
        true
      end
    end

    private class ExposeSentMethods < Crystal::Transformer
      def initialize(@names : Set(String))
      end

      def transform(node : Crystal::VisibilityModifier) : Crystal::ASTNode
        if node.modifier != Crystal::Visibility::Public && (definition = node.exp).is_a?(Crystal::Def) &&
           @names.includes?(definition.as(Crystal::Def).name)
          def_node = definition.as(Crystal::Def)
          def_node.visibility = Crystal::Visibility::Public
          loc = def_node.location
          note = Notes.record("PrivateSend", loc.try(&.filename).try(&.to_s) || "",
            loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
          Notes.tag(def_node, note)
          return def_node
        end
        node.exp = node.exp.transform(self).as(Crystal::ASTNode)
        node
      end

      def transform(node : Crystal::Expressions) : Crystal::ASTNode
        node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
        node
      end
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      scan_classes(node)
      scope = Scope.new
      collect_methods(node.body, scope)
      @class_stack << scope
      node.body = node.body.transform(self).as(Crystal::ASTNode)
      @class_stack.pop
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      scan_classes(node)
      scope = Scope.new
      collect_methods(node.body, scope)
      @class_stack << scope
      node.body = node.body.transform(self).as(Crystal::ASTNode)
      @class_stack.pop
      node
    end

    private def scan_classes(node : Crystal::ASTNode) : Nil
      return if @scanned
      @scanned = true
      collector = ClassPathCollector.new
      node.accept(collector)
      @class_paths = collector.paths
    end

    def transform(node : Crystal::Def) : Crystal::ASTNode
      @singleton_stack << !node.receiver.nil?
      literals = {} of String => Array(String)
      collector = HashLiteralCollector.new(literals)
      node.body.try(&.accept(collector))
      @hash_liters_stack << literals
      suffixes = {} of String => String
      node.body.try(&.accept(SuffixCollector.new(suffixes)))
      @suffix_stack << suffixes

      node.args.each do |arg|
        arg.default_value = arg.default_value.try(&.transform(self).as(Crystal::ASTNode))
      end
      node.body = node.body.transform(self).as(Crystal::ASTNode)
      node.receiver = node.receiver.try(&.transform(self).as(Crystal::ASTNode))
      node.double_splat = node.double_splat.try(&.transform(self).as(Crystal::Arg))
      node.block_arg = node.block_arg.try(&.transform(self).as(Crystal::Arg))

      @hash_liters_stack.pop
      @suffix_stack.pop
      @singleton_stack.pop
      node
    end

    def transform(node : Crystal::Call) : Crystal::ASTNode
      node.obj = node.obj.try(&.transform(self).as(Crystal::ASTNode))
      node.args = node.args.map(&.transform(self).as(Crystal::ASTNode))
      node.named_args = node.named_args.try(&.map { |na|
        Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
      })
      node.block = node.block.try(&.transform(self).as(Crystal::Block))

      if node.name == "const_get" && node.args.size == 1 &&
         node.block.nil? && node.named_args.nil? &&
         (namespace = node.obj.as?(Crystal::Path))
        if rewritten = lower_const_get(namespace, node.args[0], node.location)
          return rewritten
        end
      end

      return node unless DYNAMIC_NAMES.includes?(node.name)
      return node if node.args.empty? || node.block || node.named_args

      receiver = node.obj
      method_expr = node.args[0]
      value_args = node.args[1..]

      if literal = literal_method_name(method_expr)
        return direct_call(receiver, literal, value_args, node.location)
      end

      candidates = candidates_for(receiver, method_expr, value_args.size)
      if candidates.empty?
        loc = node.location
        file = loc.try(&.filename).try(&.to_s) || ""
        note = Notes.record("DynamicDispatch", file,
          loc.try(&.line_number) || 0, loc.try(&.column_number) || 0)
        Notes.tag(node, note)
        return node
      end

      build_case(receiver, method_expr, value_args, candidates, node.location)
    end

    # `Namespace.const_get(name)` over classes defined in this program becomes
    # a case returning the class object; Crystal can call `.new` on the union.
    private def lower_const_get(namespace : Crystal::Path, name_expr : Crystal::ASTNode,
                                location : Crystal::Location?) : Crystal::ASTNode?
      names = namespace.names
      candidates = @class_paths.select do |path|
        path.size == names.size + 1 && path[0...names.size] == names
      end
      if (var = name_expr.as?(Crystal::Var)) &&
         (suffix = @suffix_stack.last?.try(&.[var.name]?))
        filtered = candidates.select { |path| path.last.ends_with?(suffix) }
        candidates = filtered unless filtered.empty?
      end
      return nil if candidates.empty?

      cond = Crystal::Call.new(name_expr.clone.as(Crystal::ASTNode), "to_s")
      whens = [] of Crystal::When
      candidates.each do |path|
        short = path.last
        class_path = Crystal::Path.new(path).as(Crystal::ASTNode)
        whens << Crystal::When.new(Crystal::StringLiteral.new(short).as(Crystal::ASTNode), class_path)
      end
      error = Crystal::Call.new(
        Crystal::Path.new("NameError").as(Crystal::ASTNode), "new",
        [Crystal::StringLiteral.new("unknown constant").as(Crystal::ASTNode)]).as(Crystal::ASTNode)
      else_node = Crystal::Call.new(nil, "raise", [error]).as(Crystal::ASTNode)
      result = Crystal::Case.new(cond.as(Crystal::ASTNode), whens, else_node, false).as(Crystal::ASTNode)
      result.location = location
      result
    end

    private class ClassPathCollector < Crystal::Visitor
      getter paths = [] of Array(String)
      @scope = [] of String

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::ClassDef)
        node.name.names.each { |part| @scope << part }
        @paths << @scope.dup
        true
      end

      def end_visit(node : Crystal::ClassDef)
        node.name.names.size.times { @scope.pop }
      end

      def visit(node : Crystal::ModuleDef)
        node.name.names.each { |part| @scope << part }
        true
      end

      def end_visit(node : Crystal::ModuleDef)
        node.name.names.size.times { @scope.pop }
      end
    end

    private def direct_call(receiver : Crystal::ASTNode?, name : String,
                            args : Array(Crystal::ASTNode), location : Crystal::Location?) : Crystal::ASTNode
      call = Crystal::Call.new(
        receiver,
        name,
        args.map(&.clone.as(Crystal::ASTNode)))
      call.location = location
      call
    end

    private def literal_method_name(node : Crystal::ASTNode) : String?
      value = case node
              when Crystal::SymbolLiteral then node.value
              when Crystal::StringLiteral then node.value
              else                             return nil
              end
      name = value.lchop(':')
      name.empty? ? nil : name
    end

    private def candidates_for(receiver : Crystal::ASTNode?, method_expr : Crystal::ASTNode,
                               arg_count : Int32) : Array(String)
      self_receiver = receiver.nil? ||
                      (receiver.is_a?(Crystal::Var) && receiver.as(Crystal::Var).name == "self")
      if self_receiver
        scope = @class_stack.last?
        return [] of String unless scope
        methods = @singleton_stack.last? ? scope.singleton_methods : scope.instance_methods
        suffix = nil
        prefix = nil
        if interp = method_expr.as?(Crystal::StringInterpolation)
          if first = interp.expressions.first?.as?(Crystal::StringLiteral)
            prefix = first.value
          end
          if last = interp.expressions.last?.as?(Crystal::StringLiteral)
            suffix = last.value
          end
        end
        methods.select do |name, arity|
          next false if name == "initialize"
          next false unless arg_count >= arity.min && arg_count <= arity.max
          next false if suffix && !name.ends_with?(suffix)
          next false if prefix && !name.starts_with?(prefix)
          true
        end.keys
      else
        if (call = method_expr.as?(Crystal::Call)) && call.name == "[]" &&
           call.args.size == 1 && (obj = call.obj).is_a?(Crystal::Var)
          if values = @hash_liters_stack.last?.try(&.[obj.as(Crystal::Var).name]?)
            return values
          end
        end
        [] of String
      end
    end

    private def build_case(receiver : Crystal::ASTNode?, method_expr : Crystal::ASTNode,
                           value_args : Array(Crystal::ASTNode), candidates : Array(String),
                           location : Crystal::Location?) : Crystal::ASTNode
      receiver_node = receiver || Crystal::Var.new("self")
      name_call = Crystal::Call.new(method_expr.clone.as(Crystal::ASTNode), "to_s")
      whens = [] of Crystal::When
      candidates.each do |name|
        branch = Crystal::Call.new(
          receiver_node.clone.as(Crystal::ASTNode),
          name,
          value_args.map(&.clone.as(Crystal::ASTNode)))
        whens << Crystal::When.new(Crystal::StringLiteral.new(name).as(Crystal::ASTNode), branch.as(Crystal::ASTNode))
      end
      raise_args = [Crystal::StringLiteral.new("undefined method").as(Crystal::ASTNode)]
      else_node = Crystal::Call.new(nil, "raise", raise_args).as(Crystal::ASTNode)
      result = Crystal::Case.new(name_call.as(Crystal::ASTNode), whens, else_node, false).as(Crystal::ASTNode)
      result.location = location
      result
    end

    private def collect_methods(body : Crystal::ASTNode?, scope : Scope) : Nil
      statements(body).each do |statement|
        case statement
        when Crystal::Def
          definition = statement.as(Crystal::Def)
          next if definition.splat_index || definition.double_splat
          next if definition.args.any? { |arg| arg.name.empty? }
          next if definition.block_arg || contains_yield?(definition.body)
          arity = arity_for(definition)
          target = definition.receiver ? scope.singleton_methods : scope.instance_methods
          target[definition.name] = arity
        when Crystal::Call
          call = statement.as(Crystal::Call)
          next unless call.obj.nil?
          case call.name
          when "property"
            call.args.each do |arg|
              if name = attribute_name(arg)
                scope.instance_methods[name] = Arity.new(0, 0)
                scope.instance_methods["#{name}="] = Arity.new(1, 1)
              end
            end
          when "getter"
            call.args.each do |arg|
              if name = attribute_name(arg)
                scope.instance_methods[name] = Arity.new(0, 0)
              end
            end
          when "setter"
            call.args.each do |arg|
              if name = attribute_name(arg)
                scope.instance_methods["#{name}="] = Arity.new(1, 1)
              end
            end
          end
        end
      end
    end

    private def arity_for(definition : Crystal::Def) : Arity
      min = 0
      max = definition.args.size
      definition.args.each do |arg|
        min += 1 if arg.default_value.nil? && !arg.name.empty?
      end
      Arity.new(min, max)
    end

    private def attribute_name(node : Crystal::ASTNode) : String?
      case node
      when Crystal::SymbolLiteral
        node.value.lchop(':')
      when Crystal::TypeDeclaration
        if (var = node.var).is_a?(Crystal::Var)
          var.as(Crystal::Var).name
        end
      when Crystal::Var
        node.name
      end
    end

    private def statements(body : Crystal::ASTNode?) : Array(Crystal::ASTNode)
      case body
      when nil                  then [] of Crystal::ASTNode
      when Crystal::Expressions then body.expressions
      when Crystal::Nop         then [] of Crystal::ASTNode
      else                           [body]
      end
    end

    private def contains_yield?(node : Crystal::ASTNode?) : Bool
      finder = YieldFinder.new
      node.try(&.accept(finder))
      finder.found?
    end

    private class YieldFinder < Crystal::Visitor
      getter? found = false

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Yield)
        @found = true
        false
      end
    end

    private class SuffixCollector < Crystal::Visitor
      def initialize(@suffixes : Hash(String, String))
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Def)
        false
      end

      def visit(node : Crystal::Assign)
        target = node.target
        if target.is_a?(Crystal::Var)
          if suffix = string_suffix(node.value)
            @suffixes[target.as(Crystal::Var).name] = suffix
          end
        end
        true
      end

      private def string_suffix(node : Crystal::ASTNode?) : String?
        case node
        when Crystal::StringLiteral
          node.value
        when Crystal::Call
          if node.name == "+" && !node.args.empty?
            string_suffix(node.args.last)
          end
        when Crystal::StringInterpolation
          if (last = node.expressions.last?).is_a?(Crystal::StringLiteral)
            last.as(Crystal::StringLiteral).value
          end
        end
      end
    end

    private class HashLiteralCollector < Crystal::Visitor
      def initialize(@values : Hash(String, Array(String)))
      end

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
        value = node.value
        if target.is_a?(Crystal::Var) && value.is_a?(Crystal::HashLiteral)
          names = [] of String
          all_literal = true
          value.as(Crystal::HashLiteral).entries.each do |entry|
            case entry.value
            when Crystal::SymbolLiteral
              names << entry.value.as(Crystal::SymbolLiteral).value.lchop(':')
            when Crystal::StringLiteral
              names << entry.value.as(Crystal::StringLiteral).value
            else
              all_literal = false
              break
            end
          end
          if all_literal && !names.empty?
            @values[target.as(Crystal::Var).name] = names
          end
        end
        true
      end
    end
  end
end
