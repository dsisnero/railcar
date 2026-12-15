# The ordered list of AST passes and the per-run context they share.
#
# Ordering constraints used to live only in comments beside a chain of
# `ast.transform(...)` calls in `src/cli.cr`. A pass that had to run before or
# after another could be moved by accident without any test noticing. The
# manifest below is the single list `transpile` executes, and every ordering
# constraint is declared in the pass's `requires` list. `spec/pipeline_spec.cr`
# checks that the dependencies are acyclic and come before their dependent,
# that names are unique, and that the manifest is the complete chain.
#
# Add a pass here, next to the passes it depends on, rather than inserting a
# bare transform in `transpile`.

require "compiler/crystal/syntax"
require "./filters/require_rewriter"
require "./filters/ivar_annotations"
require "./filters/struct_new"
require "./filters/keyword_arguments"
require "./filters/forwardable"
require "./filters/module_functions"
require "./filters/class_ivars"
require "./filters/top_level_includes"
require "./filters/recursive_lambdas"
require "./filters/proc_literals"
require "./filters/block_params"
require "./filters/optional_blocks"
require "./filters/method_missing"
require "./filters/require_guard"
require "./filters/constant_hoist"
require "./filters/reserved_methods"
require "./filters/conditional_types"
require "./filters/hoist_defs"
require "./filters/ruby_methods"
require "./filters/enumerable_include"
require "./filters/superclass_order"
require "./filters/dynamic_dispatch"
require "./filters/class_var_types"
require "./filters/index_access"
require "./filters/attribute_reads"
require "./filters/string_append"
require "./filters/apply_observations"
require "./filters/attribute_types"
require "./filters/empty_collection_types"
require "./filters/default_value_casts"
require "./filters/argument_casts"
require "./filters/ivar_assignment_casts"
require "./filters/parameter_types"
require "./filters/nil_stripping"
require "./filters/unsupported_stubs"
require "./filters/conditional_arguments"
require "./generator/observation_types"

module Railcar
  module Pipeline
    # Per-translation inputs that passes may need. Observations are loaded once
    # and shared by ApplyObservations/AttributeTypes/EmptyCollectionTypes;
    # annotations and the require rewriter are optional.
    class Context
      getter annotations : Hash(String, Hash(String, String))?
      getter observations : ObservationTypes?
      getter requires : RequireRewriter?
      getter observed_returns : Hash(String, String)
      getter observed_classes : Set(String)
      getter keyword_methods : Set(String)
      getter? initialize_keywords : Bool

      def initialize(@annotations = nil, @observations = nil, @requires = nil,
                     keyword_methods : Set(String)? = nil,
                     @initialize_keywords : Bool = false)
        @observed_returns = @observations.try(&.returns) || {} of String => String
        @observed_classes = @observations.try(&.observed_classes) || Set(String).new
        @keyword_methods = keyword_methods || Set(String).new
      end

      def self.load(observations_path : String?, annotations_path : String?,
                    requires : RequireRewriter? = nil,
                    keyword_methods : Set(String)? = nil,
                    initialize_keywords : Bool = false) : Context
        observations = observations_path.try { |path| ObservationTypes.load(path) }
        annotations = annotations_path.try { |path| IvarAnnotations.load(path) }
        new(annotations, observations, requires, keyword_methods, initialize_keywords)
      end
    end

    record Pass, name : String, requires : Array(String),
      apply : Proc(Crystal::ASTNode, Context, Crystal::ASTNode)

    PASSES = [
      Pass.new("RequireRewriter", Array(String).new,
        ->(ast : Crystal::ASTNode, ctx : Context) {
          rewriter = ctx.requires
          rewriter ? rewriter.transform(ast) : ast
        }),
      Pass.new("IvarAnnotations", ["RequireRewriter"],
        ->(ast : Crystal::ASTNode, ctx : Context) {
          annotations = ctx.annotations
          annotations ? ast.transform(IvarAnnotations.new(annotations)) : ast
        }),
      Pass.new("StructNew", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(StructNew.new) }),
      # Before KeywordArguments: Struct.new(keyword_init: true) must still have
      # its named argument rather than being folded into a positional Hash.
      Pass.new("KeywordArguments", ["StructNew"],
        ->(ast : Crystal::ASTNode, ctx : Context) {
          ast.transform(KeywordArguments.new(ctx.keyword_methods, ctx.initialize_keywords?))
        }),
      # Forwardable generates `delegate ... to:`; it must run after
      # KeywordArguments so generated calls are not rewritten as input.
      Pass.new("Forwardable", ["KeywordArguments"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(Forwardable.new) }),
      Pass.new("ModuleFunctions", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ModuleFunctions.new) }),
      Pass.new("ClassIvars", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ClassIvars.new) }),
      Pass.new("TopLevelIncludes", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(TopLevelIncludes.new) }),
      Pass.new("RecursiveLambdas", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(RecursiveLambdas.new) }),
      # After RecursiveLambdas so call-site types are already applied to
      # recursive lambdas; this pass handles plain lambdas/procs and `->`.
      Pass.new("ProcLiterals", ["RecursiveLambdas"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ProcLiterals.new) }),
      Pass.new("BlockParams", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(BlockParams.new) }),
      Pass.new("OptionalBlocks", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(OptionalBlocks.new) }),
      Pass.new("MethodMissing", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(MethodMissing.new) }),
      # Before ConstantHoist: a require guard wrapping a constant assignment
      # must be unwrapped first, or the assignments get hoisted out of both
      # branches and collide.
      Pass.new("RequireGuard", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(RequireGuard.new) }),
      Pass.new("ConstantHoist", ["RequireGuard"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ConstantHoist.new) }),
      Pass.new("ReservedMethods", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ReservedMethods.new) }),
      Pass.new("ConditionalTypes", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ConditionalTypes.new) }),
      Pass.new("HoistDefs", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(HoistDefs.new) }),
      Pass.new("RubyMethods", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(RubyMethods.new) }),
      Pass.new("EnumerableInclude", ["RubyMethods"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { EnumerableInclude.new.process(ast) }),
      Pass.new("SuperclassOrder", ["RubyMethods"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(SuperclassOrder.new) }),
      # Lower resolvable send/public_send to static cases before IndexAccess
      # rewrites the hash lookup used to enumerate method names.
      Pass.new("DynamicDispatch", ["RubyMethods"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(DynamicDispatch.new) }),
      Pass.new("ClassVarTypes", ["DynamicDispatch"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ClassVarTypes.new) }),
      Pass.new("IndexAccess", ["DynamicDispatch"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(IndexAccess.new) }),
      Pass.new("AttributeReads", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(AttributeReads.new) }),
      Pass.new("ApplyObservations", Array(String).new,
        ->(ast : Crystal::ASTNode, ctx : Context) {
          observations = ctx.observations
          observations ? ast.transform(ApplyObservations.new(observations)) : ast
        }),
      Pass.new("AttributeTypes", ["ApplyObservations"],
        ->(ast : Crystal::ASTNode, ctx : Context) {
          observations = ctx.observations
          observations ? ast.transform(AttributeTypes.new(observations)) : ast
        }),
      # Gathers signatures from restrictions and defaults added by the
      # observation/struct passes. Runs before ParameterTypes so inferred
      # restrictions do not create casts at the call sites they came from.
      Pass.new("ArgumentCasts", ["StructNew", "ApplyObservations", "AttributeTypes"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ArgumentCasts.new) }),
      # Infers missing parameter restrictions and returns; must run before the
      # passes that consume restrictions as evidence.
      Pass.new("ParameterTypes", ["ArgumentCasts", "ApplyObservations", "AttributeTypes"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ParameterTypes.new) }),
      # ParameterTypes may add restrictions that did not exist when ArgumentCasts
      # first ran (for example a method whose parameter had no observed type).
      # Cast the call sites against those newly inferred restrictions too.
      Pass.new("ParameterCasts", ["ParameterTypes"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ArgumentCasts.new) }),
      # After AttributeReads: a bare `out << x` has to have become `@out`
      # first, or the assignment this pass emits would write to a local.
      # After ParameterTypes: a parameter whose restriction came from
      # observations must be known to be a String before `<<` is lowered.
      Pass.new("StringAppend", ["AttributeReads", "ParameterTypes"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(StringAppend.new) }),
      # Observation and inferred restrictions seed collection element types.
      Pass.new("EmptyCollectionTypes", ["ApplyObservations", "ParameterTypes"],
        ->(ast : Crystal::ASTNode, ctx : Context) {
          EmptyCollectionTypes.apply(ast, ctx.observed_returns)
        }),
      Pass.new("DefaultValueCasts", ["EmptyCollectionTypes"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(DefaultValueCasts.new) }),
      Pass.new("IvarAssignmentCasts", ["DefaultValueCasts"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(IvarAssignmentCasts.new) }),
      Pass.new("NilStripping", ["IvarAssignmentCasts"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(NilStripping.new) }),
      Pass.new("UnsupportedStubs", Array(String).new,
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(UnsupportedStubs.new) }),
      # Last, deliberately: it inserts assignments into statement lists, and
      # any later pass that rebuilds an Expressions would undo the hoist.
      Pass.new("ConditionalArguments", ["UnsupportedStubs"],
        ->(ast : Crystal::ASTNode, _ctx : Context) { ast.transform(ConditionalArguments.new) }),
    ] of Pass

    # Verify the manifest's own invariants. Exposed so specs and future tools
    # check the table itself rather than discovering order bugs at generation
    # time.
    def self.validate! : Nil
      seen = Set(String).new
      PASSES.each_with_index do |pass, index|
        if seen.includes?(pass.name)
          raise ArgumentError.new("duplicate pipeline pass: #{pass.name}")
        end
        pass.requires.each do |required|
          position = PASSES.index { |candidate| candidate.name == required }
          unless position
            raise ArgumentError.new("#{pass.name} requires unknown pass #{required}")
          end
          unless position < index
            raise ArgumentError.new("#{pass.name} requires #{required}, which runs later")
          end
        end
        seen << pass.name
      end
    end

    def self.apply(ast : Crystal::ASTNode, context : Context) : Crystal::ASTNode
      timing = ENV["RAILCAR_TIMING"]?
      PASSES.each do |pass|
        started = Time.instant
        ast = pass.apply.call(ast, context)
        if timing
          elapsed = (Time.instant - started).total_seconds
          STDERR.puts "  %-22s %6.3fs" % [pass.name, elapsed]
        end
      end
      ast
    end
  end
end
