# Filter: lower Ruby's optional-block methods to Crystal overloads.
#
# Ruby lets a method test `block_given?` and yield only when a block was
# passed:
#
#   def with_block
#     return "no block" unless block_given?
#     yield 21
#   end
#
#   with_block            # => "no block"
#   with_block { |n| n*2 } # => 42
#
# Crystal cannot express this in one method: any method containing `yield`
# requires a block at every call site, and a captured block argument is also
# required. Crystal can, however, overload on block presence. The method is
# emitted twice:
#
#   def with_block
#     return "no block" unless false
#     raise "no block given (yield)"
#   end
#   def with_block(&__railcar_block : Int32 -> Railcar::Any)
#     return "no block" unless true
#     __railcar_block.call(21)
#   end
#
# `yield` becomes a call on the captured block in the block overload and a
# LocalJumpError-style raise in the no-block one; `block_given?` folds to the
# constant true/false for each. Argument types come from the yield expressions
# and from literal blocks at call sites, with Railcar::Any as the marked
# fallback.

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"

module Railcar
  class OptionalBlocks < Crystal::Transformer
    @sites = {} of String => Array(Array(String?))
    @scanned = false

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      unless @scanned
        @scanned = true
        finder = CallSiteFinder.new
        node.accept(finder)
        @sites = finder.calls
      end
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    def transform(node : Crystal::Def) : Crystal::ASTNode
      if block_arg = node.block_arg
        if block_name = block_arg.name.presence
          if !block_name.empty? && block_presence_used?(node.body, block_name) &&
             !contains_yield?(node.body)
            return split_captured_block(node, block_name)
          end
        end
        return transform_children(node)
      end

      finder = ShapeFinder.new
      node.body.accept(finder)
      return transform_children(node) unless finder.has_yield? && finder.has_block_given?

      types = finder.types
      if sites = @sites[node.name]?
        if (site = sites.find { |s| s.size == types.size })
          types = types.map_with_index { |type, index|
            type == "ANY" ? (site[index]? || "ANY") : type
          }
        end
      end

      block_name = "__railcar_block"
      inputs = types.map do |type|
        if type == "ANY"
          note = Notes.record("BlockParameterType",
            node.location.try(&.filename).try(&.to_s) || "",
            node.location.try(&.line_number) || 0,
            node.location.try(&.column_number) || 0)
          Notes.tag(node, note)
        end
        Crystal::Parser.parse(type == "ANY" ? "Railcar::Any" : type).as(Crystal::ASTNode)
      end
      output = Crystal::Parser.parse("Railcar::Any").as(Crystal::ASTNode)
      restriction = Crystal::ProcNotation.new(inputs, output)

      with_block_body = WithBlockBody.new(block_name).transform(node.body.clone)
      without_block_body = WithoutBlockBody.new.transform(node.body.clone)

      with_block = build_def(node, with_block_body,
        Crystal::Arg.new(block_name, restriction: restriction), types.size)
      without_block = build_def(node, without_block_body)

      result = Crystal::Expressions.new([
        with_block.as(Crystal::ASTNode),
        without_block.as(Crystal::ASTNode),
      ])
      result.location = node.location
      result
    end

    private def block_presence_used?(node : Crystal::ASTNode?, block_name : String) : Bool
      finder = BlockPresenceFinder.new(block_name)
      node.try(&.accept(finder))
      finder.found?
    end

    private def contains_yield?(node : Crystal::ASTNode?) : Bool
      finder = YieldFinder.new
      node.try(&.accept(finder))
      finder.found?
    end

    # Ruby lets a captured block be optional (`if block`). Crystal requires a
    # captured block at every call site, so emit block and no-block overloads.
    private def split_captured_block(node : Crystal::Def, block_name : String) : Crystal::ASTNode
      with_block_body = node.body.clone
      without_block_body = WithoutCapturedBlockBody.new(block_name).transform(node.body.clone)
      with_block = build_def(node, with_block_body, node.block_arg.try(&.clone.as(Crystal::Arg)),
        node.block_arity)
      without_block = build_def(node, without_block_body)
      result = Crystal::Expressions.new([
        with_block.as(Crystal::ASTNode),
        without_block.as(Crystal::ASTNode),
      ])
      result.location = node.location
      result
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

    private class BlockPresenceFinder < Crystal::Visitor
      getter? found = false

      def initialize(@block_name : String)
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Def)
        false
      end

      def visit(node : Crystal::If)
        unless block_condition_truth(node.cond).nil?
          @found = true
          return false
        end
        true
      end

      def visit(node : Crystal::Unless)
        unless block_condition_truth(node.cond).nil?
          @found = true
          return false
        end
        true
      end

      private def block_condition_truth(cond : Crystal::ASTNode) : Bool?
        case cond
        when Crystal::Var
          cond.name == @block_name ? false : nil
        when Crystal::Not
          inner = block_condition_truth(cond.exp)
          inner.nil? ? nil : !inner
        when Crystal::Call
          if cond.args.empty? && (obj = cond.obj).is_a?(Crystal::Var) &&
             obj.as(Crystal::Var).name == @block_name
            case cond.name
            when "nil?" then true
            when "!"    then false
            end
          end
        end
      end
    end

    private class WithoutCapturedBlockBody < Crystal::Transformer
      def initialize(@block_name : String)
      end

      def transform(node : Crystal::If) : Crystal::ASTNode
        truth = block_condition_truth(node.cond)
        unless truth.nil?
          return truth ? transform(node.then) : transform_else(node.else)
        end
        node.cond = node.cond.transform(self)
        node.then = node.then.transform(self)
        node.else = node.else.transform(self).as(Crystal::ASTNode)
        node
      end

      def transform(node : Crystal::Unless) : Crystal::ASTNode
        truth = block_condition_truth(node.cond)
        unless truth.nil?
          return truth ? transform_else(node.else) : transform(node.then)
        end
        node.cond = node.cond.transform(self)
        node.then = node.then.transform(self)
        node.else = node.else.transform(self).as(Crystal::ASTNode)
        node
      end

      private def transform_else(node : Crystal::ASTNode?) : Crystal::ASTNode
        return Crystal::Nop.new.as(Crystal::ASTNode) unless node
        transform(node)
      end

      private def block_condition_truth(cond : Crystal::ASTNode) : Bool?
        case cond
        when Crystal::Var
          cond.name == @block_name ? false : nil
        when Crystal::Not
          inner = block_condition_truth(cond.exp)
          inner.nil? ? nil : !inner
        when Crystal::Call
          if cond.args.empty? && (obj = cond.obj).is_a?(Crystal::Var) &&
             obj.as(Crystal::Var).name == @block_name
            case cond.name
            when "nil?" then true
            when "!"    then false
            end
          end
        end
      end
    end

    private def transform_children(node : Crystal::Def) : Crystal::ASTNode
      node.args.map! { |a| a.transform(self).as(Crystal::Arg) }
      node.body = node.body.transform(self)
      node.receiver = node.receiver.try(&.transform(self))
      node.double_splat = node.double_splat.try(&.transform(self))
      node.block_arg = node.block_arg.try(&.transform(self).as(Crystal::Arg))
      node
    end

    private def build_def(original : Crystal::Def, body : Crystal::ASTNode,
                          block_arg : Crystal::Arg? = nil,
                          block_arity : Int32? = nil) : Crystal::Def
      args = original.args.map { |a| a.clone.as(Crystal::Arg) }
      definition = Crystal::Def.new(
        original.name, args,
        body: body,
        receiver: original.receiver.try(&.clone),
        block_arg: block_arg,
        return_type: original.return_type.try(&.clone),
        block_arity: block_arity,
        splat_index: original.splat_index,
        double_splat: original.double_splat.try(&.clone.as(Crystal::Arg)))
      definition.location = original.location
      definition
    end

    private class CallSiteFinder < Crystal::Visitor
      getter calls = {} of String => Array(Array(String?))

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Call)
        if block = node.block
          types = block.args.map do |var|
            var.name.empty? ? nil : Types.hints_for(var.name, block.body)
          end
          (@calls[node.name] ||= [] of Array(String?)) << types
        end
        true
      end
    end

    private class ShapeFinder < Crystal::Visitor
      getter? has_yield = false
      getter? has_block_given = false
      property types : Array(String) = [] of String

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Yield)
        unless @has_yield
          @has_yield = true
          @types = node.exps.map { |e| Types.infer(e) || "ANY" }
        end
        true
      end

      def visit(node : Crystal::Call)
        if node.obj.nil? && node.args.empty? && node.name == "block_given?"
          @has_block_given = true
        end
        true
      end
    end

    private class WithBlockBody < Crystal::Transformer
      def initialize(@block_name : String)
      end

      def transform(node : Crystal::Yield) : Crystal::ASTNode
        args = node.exps.map { |e| e.transform(self).as(Crystal::ASTNode) }
        Crystal::Call.new(Crystal::Var.new(@block_name), "call", args)
      end

      def transform(node : Crystal::Call) : Crystal::ASTNode
        if node.obj.nil? && node.args.empty? && node.name == "block_given?"
          return Crystal::BoolLiteral.new(true).at(node.location)
        end
        node.obj = node.obj.try(&.transform(self))
        node.args = node.args.map { |a| a.transform(self).as(Crystal::ASTNode) }
        node.named_args = node.named_args.try(&.map { |na|
          Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
        })
        node.block = node.block.try(&.transform(self).as(Crystal::Block))
        node.block_arg = node.block_arg.try(&.transform(self))
        node
      end
    end

    private class WithoutBlockBody < Crystal::Transformer
      def transform(node : Crystal::Yield) : Crystal::ASTNode
        Crystal::Call.new(nil, "raise", [
          Crystal::StringLiteral.new("no block given (yield)").as(Crystal::ASTNode),
        ])
      end

      def transform(node : Crystal::Call) : Crystal::ASTNode
        if node.obj.nil? && node.args.empty? && node.name == "block_given?"
          return Crystal::BoolLiteral.new(false).at(node.location)
        end
        node.obj = node.obj.try(&.transform(self))
        node.args = node.args.map { |a| a.transform(self).as(Crystal::ASTNode) }
        node.named_args = node.named_args.try(&.map { |na|
          Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
        })
        node.block = node.block.try(&.transform(self).as(Crystal::Block))
        node.block_arg = node.block_arg.try(&.transform(self))
        node
      end
    end
  end
end
