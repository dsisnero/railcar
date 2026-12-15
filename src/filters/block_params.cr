# Filter: give captured Ruby block parameters a Crystal Proc type.
#
# When Ruby's `&blk` is used as a value (`blk.call(...)`, stored or passed on),
# Crystal must capture it as a Proc, and a Proc parameter needs an explicit
# type in the method signature:
#
#   def take_block(&blk)    ->   def take_block(&blk : Int32 -> Railcar::Any)
#     blk.call(3)
#   end
#
# Ruby has no types, so they are recovered as cheaply as possible:
#
#   1. from block literals at call sites (`take_block { |n| n * n }` hints n
#      is Int32 through its arithmetic use);
#   2. from how the method body calls the block (`blk.call(3)` says Int32);
#   3. otherwise Railcar::Any, which admits every argument and is marked.
#
# Truthiness-only `&blk` parameters were already lowered to `block_given?` by
# the translator and never carry a block_arg, so this only touches methods that
# actually need a captured Proc.

require "compiler/crystal/syntax"
require "./types"
require "../generator/translation_notes"

module Railcar
  class BlockParams < Crystal::Transformer
    @calls = {} of String => Array(Array(String?))
    @scanned = false

    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      scan(node) unless @scanned
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      node
    end

    def transform(node : Crystal::Def) : Crystal::ASTNode
      if (arg = node.block_arg) && arg.restriction.nil? && !arg.name.empty?
        types = resolve_types(node.name, arg.name, node.body)
        inputs = types.map do |type|
          if type == "ANY"
            note = Notes.record("BlockParameterType",
              node.location.try(&.filename).try(&.to_s) || "",
              node.location.try(&.line_number) || 0,
              node.location.try(&.column_number) || 0)
            Notes.tag(arg, note)
          end
          Crystal::Parser.parse(type == "ANY" ? "Railcar::Any" : type).as(Crystal::ASTNode)
        end
        output = Crystal::Parser.parse("Railcar::Any").as(Crystal::ASTNode)
        arg.restriction = Crystal::ProcNotation.new(inputs, output)
        node.block_arity = types.size
      end

      node.args.map! { |a| a.transform(self).as(Crystal::Arg) }
      node.body = node.body.transform(self)
      node.receiver = node.receiver.try(&.transform(self))
      node.double_splat = node.double_splat.try(&.transform(self))
      node.block_arg = node.block_arg.try(&.transform(self).as(Crystal::Arg))
      node
    end

    private def scan(node : Crystal::ASTNode) : Nil
      @scanned = true
      finder = CallSiteFinder.new
      node.accept(finder)
      @calls = finder.calls
    end

    private def resolve_types(method_name : String, block_name : String,
                              body : Crystal::ASTNode) : Array(String)
      site_types : Array(String)? = nil
      if sites = @calls[method_name]?
        # Method names collide across classes in a whole-gem translation, so
        # use the most common literal-block arity and keep each position only
        # when the sites agree on its type. Arity is evidence even when the
        # types are unknown: Crystal enforces the captured block's input count.
        shapes = sites.reject(&.empty?)
        unless shapes.empty?
          grouped = {} of Int32 => Array(Array(String?))
          shapes.each { |types| (grouped[types.size] ||= [] of Array(String?)) << types }
          best_size, best_shapes = grouped.max_by { |_size, list| list.size }
          types = (0...best_size).map do |index|
            candidates = best_shapes.map { |shape| shape[index]? || "ANY" }.uniq
            candidates.size == 1 ? candidates.first.not_nil! : "ANY"
          end
          site_types = types
          return types unless types.all? { |type| type == "ANY" }
        end
      end

      finder = BlockCallFinder.new(block_name)
      body.accept(finder)
      if types = finder.types
        return types
      end
      return site_types if site_types

      # No evidence for the arity either; assume a single parameter of Any.
      ["ANY"]
    end

    # Collects literal block argument types for every call that has a block.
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

    # Looks for `blk.call(x)` / `blk[x]` in the method body.
    private class BlockCallFinder < Crystal::Visitor
      getter types : Array(String)? = nil

      def initialize(@block_name : String)
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      def visit(node : Crystal::Call)
        if (obj = node.obj).is_a?(Crystal::Var) &&
           obj.as(Crystal::Var).name == @block_name &&
           node.name.in?("call", "[]")
          @types ||= node.args.map { |a| Types.infer(a) || "ANY" }
        end
        true
      end

      def visit(node : Crystal::Yield)
        @types ||= node.exps.map { |a| Types.infer(a) || "ANY" }
        true
      end
    end
  end
end
