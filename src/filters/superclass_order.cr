# Filter: forward-declare a superclass that Ruby lets a file define later.
#
# Ruby resolves a superclass when the class statement runs, but a class may be
# reopened after a subclass that refers to it (and gems rely on stdlib classes
# being loaded first). Crystal requires the superclass type to exist when the
# subclass is declared:
#
#   class DateTime < Date   # Crystal: undefined constant Date
#   end
#   class Date
#   end
#
# Emitting an empty forward declaration just before the subclass preserves
# the file order and lets the later full definition reopen the class. The
# declaration copies the target's superclass so Crystal's superclass check
# sees the same parent in both definitions.

require "compiler/crystal/syntax"

module Railcar
  class SuperclassOrder < Crystal::Transformer
    def transform(node : Crystal::Expressions) : Crystal::ASTNode
      node.expressions = node.expressions.map { |e| e.transform(self).as(Crystal::ASTNode) }
      forward_declare(node)
      node
    end

    def transform(node : Crystal::ModuleDef) : Crystal::ASTNode
      node.body = node.body.transform(self)
      node
    end

    def transform(node : Crystal::ClassDef) : Crystal::ASTNode
      node.body = node.body.transform(self)
      node
    end

    private def forward_declare(node : Crystal::Expressions) : Nil
      exprs = node.expressions
      classes = {} of String => Crystal::ClassDef
      exprs.each do |expr|
        next unless expr.is_a?(Crystal::ClassDef)
        klass = expr.as(Crystal::ClassDef)
        name = klass.name.names.join("::")
        existing = classes[name]?
        if existing.nil? || (existing.superclass.nil? && !klass.superclass.nil?)
          classes[name] = klass
        end
      end
      return if classes.empty?

      seen = Set(String).new
      inserted = Set(String).new
      result = [] of Crystal::ASTNode
      exprs.each do |expr|
        if expr.is_a?(Crystal::ClassDef)
          klass = expr.as(Crystal::ClassDef)
          name = klass.name.names.join("::")
          if superclass = klass.superclass
            if super_path = superclass.as?(Crystal::Path)
              target_name = super_path.names.join("::")
              if target = classes[target_name]?
                unless seen.includes?(target_name) || inserted.includes?(target_name)
                  add_stubs(target, classes, inserted, result)
                end
              end
            end
          end
          seen << name
        end
        result << expr
      end
      node.expressions = result
    end

    private def add_stubs(target : Crystal::ClassDef,
                          classes : Hash(String, Crystal::ClassDef),
                          inserted : Set(String),
                          result : Array(Crystal::ASTNode)) : Nil
      name = target.name.names.join("::")
      return if inserted.includes?(name)
      # Mark before recursing: a cyclic Ruby `class A < B; class B < A` must
      # not recurse forever (it cannot compile in either language, but we must
      # still emit a diagnostic rather than blow the stack).
      inserted << name
      if superclass = target.superclass
        if super_path = superclass.as?(Crystal::Path)
          if parent = classes[super_path.names.join("::")]?
            add_stubs(parent, classes, inserted, result)
          end
        end
      end
      stub = Crystal::ClassDef.new(target.name, body: Crystal::Nop.new,
        superclass: target.superclass, type_vars: target.type_vars,
        abstract: target.abstract?, struct: target.struct?)
      stub.location = target.location
      result << stub.as(Crystal::ASTNode)
    end
  end
end
