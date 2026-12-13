# Reads inferred types back out of Crystal's semantic phase.
#
# This is the alternative to hand-written inference heuristics. Crystal already
# knows the type of everything; the problem is only asking it. The loop it
# enables:
#
#   1. emit with Any placeholders, so the program compiles at all
#   2. run this over the emitted source
#   3. feed the types it reports back as evidence
#   4. re-emit, now with real types instead of placeholders
#
# Types are read from the program's type registry rather than from AST nodes.
# Walker-based extraction does not work: normalization wraps the input in
# FileNode clones, so the nodes reached that way carry no types. The registry
# holds the resolved `Type` for every class, including its instance variables,
# which is the shape this needs.
#
# Honest about failure: semantic analysis stops at the first error, so a program
# that does not type-check yields the error and nothing else. That is why the
# placeholders matter -- they are what let a translation reach the point where
# it can be asked at all.
#
# Reuses src/semantic.cr, which loads the semantic phase against LLVM stubs so
# no codegen is needed.

require "compiler/crystal/syntax"

module Railcar
  class TypeInference
    record Result,
      types : Hash(String, Hash(String, String)),
      error : String? do
      def ok? : Bool
        error.nil?
      end

      def size : Int32
        types.values.sum(0) { |vars| vars.size }
      end
    end

    def self.run(source : String, filename : String = "inferred.cr") : Result
      ast = Crystal::Parser.parse(source)
      class_names = ClassNames.new
      class_names.collect(ast)

      program = Crystal::Program.new
      # Crystal >= 1.22 defines Crystal::VERSION and friends here rather than
      # in #initialize; without it the prelude's macro guard cannot expand.
      program.define_crystal_constants

      compiler = Crystal::Compiler.new
      compiler.no_codegen = true
      program.compiler = compiler

      # Requires need a location, or relative resolution fails.
      location = Crystal::Location.new(filename, 1, 1)
      wrapped = Crystal::Expressions.new([
        Crystal::Require.new("prelude").at(location),
        ast,
      ] of Crystal::ASTNode)

      normalized = program.normalize(wrapped)
      program.semantic(normalized)

      Result.new(extract(program, class_names.names), nil)
    rescue ex
      Result.new({} of String => Hash(String, String), ex.message.to_s)
    end

    # Instance variables are where the unresolved collections cluster:
    # `@rows = []` in one method and `@rows << x` in another. Crystal resolves
    # those as it types the class, so the registry has the answer.
    private def self.extract(program : Crystal::Program,
                             names : Array(String)) : Hash(String, Hash(String, String))
      result = {} of String => Hash(String, String)

      names.each do |name|
        type = program.types[name]?
        next unless type
        next if type.is_a?(Crystal::GenericClassType) && type.type_vars.any?

        vars = {} of String => String
        type.instance_vars.each do |ivar_name, var|
          next unless ivar = var.type?
          text = ivar.to_s
          next if text.empty? || text.includes?("Railcar::Any")
          vars[ivar_name] = text
        end
        result[name] = vars unless vars.empty?
      end

      result
    end

    # Collects the fully-qualified names of classes the source defines, so the
    # registry can be filtered down from the whole standard library.
    class ClassNames
      getter names = [] of String

      @scope = [] of String

      def collect(node : Crystal::ASTNode?) : Nil
        return unless node

        case node
        when Crystal::ClassDef
          @scope << node.name.names.last
          @names << @scope.join("::")
          collect(node.body)
          @scope.pop
        when Crystal::ModuleDef
          @scope << node.name.names.last
          collect(node.body)
          @scope.pop
        when Crystal::Expressions
          node.expressions.each { |e| collect(e) }
        when Crystal::If, Crystal::Unless
          collect(node.then); collect(node.else)
        when Crystal::Call
          collect(node.block.try &.body)
        end
      end
    end
  end
end
