# Translation notes: the record of everything we could not translate faithfully.
#
# The transpiler never aborts on a construct it doesn't understand. It emits the
# best approximation it can, and records a note describing what was lost. Those
# notes are rendered into the generated Crystal as comments, so a human reading
# the output can see exactly which lines are suspect and why.
#
#   # TODO(railcar T020 CaseNode) app/x.rb:12:3 -- case/when has no Crystal
#   #   equivalent; branches emitted as sequential expressions, so every branch
#   #   may execute
#
# Marker codes are derived from the Prism node type id (stable across Prism
# releases, since that numbering is part of the serialization format), so the
# same construct always carries the same code and `grep T020` finds every one.
#
# Notes are process-wide and reset per translation unit.

require "compiler/crystal/syntax"

module Railcar
  module Notes
    # What one untranslatable construct looked like and what we did instead.
    record Note,
      code : String,
      node_type : String,
      file : String,
      line : Int32,
      column : Int32,
      reason : String do
      def marker : String
        "#{code} #{node_type}"
      end

      def render(indent : String = "") : String
        "#{indent}# TODO(railcar #{marker}) #{file}:#{line}:#{column} -- #{reason}"
      end
    end

    # Why a construct has no faithful translation, and what the emitter does
    # instead. Keys are Prism node type names. Anything absent falls back to
    # DEFAULT_REASON, which is still actionable ("implement a handler").
    REASONS = {
      "AliasMethodNode"           => "aliasing has no Crystal equivalent that preserves Ruby's dynamic dispatch; the alias was skipped",
      "AndNode"                   => "emitted as a plain && expression; Ruby's short-circuit value semantics may differ at the edges",
      "ArrayPatternNode"          => "array pattern matching is not lowered yet; the pattern was emitted as a bare list",
      "BeginNode"                 => "begin/rescue/ensure not lowered yet; the body was emitted without its exception handling, so errors will propagate",
      "BlockArgumentNode"         => "block-pass argument (&:sym) is not lowered yet; the argument was dropped",
      "CaseMatchNode"             => "pattern matching (case/in) is not lowered yet; patterns were emitted as sequential expressions",
      "CaseNode"                  => "case/when has no Crystal equivalent yet; branches were emitted as sequential expressions, so EVERY branch may execute",
      "ClassVariableReadNode"     => "class variables have no direct Crystal equivalent; emitted as a constant reference",
      "ClassVariableWriteNode"    => "class variables have no direct Crystal equivalent; emitted as a constant assignment",
      "ConstantWriteNode"         => "constant assignment is not lowered yet; the value was emitted without its binding",
      "DefinedNode"               => "defined? is a runtime reflection primitive with no Crystal equivalent; emitted as nil",
      "EnsureNode"                => "ensure clause dropped; cleanup will not run",
      "GlobalVariableReadNode"    => "global variables are not modelled; emitted as a bare identifier",
      "HashPatternNode"           => "hash pattern matching is not lowered yet; the pattern was emitted as a bare list",
      "ImplicitNode"              => "implicit node in a pattern; emitted as its children",
      "InNode"                    => "case/in branches are not lowered yet; the clause was emitted as a sequential expression",
      "IndexOperatorWriteNode"    => "indexed operator assignment (h[k] += v) not lowered yet; emitted without the read-modify-write",
      "LocalVariableAndWriteNode" => "&&= assignment not lowered yet; emitted without the nil guard",
      "LocalVariableOrWriteNode"  => "||= assignment not lowered yet; emitted without the nil guard, so the value is assigned unconditionally",
      "LocalVariableTargetNode"   => "multiple/pattern assignment target is not lowered yet; the binding was dropped",
      "MatchPredicateNode"        => "pattern match predicate (in?) not lowered yet; emitted as nil",
      "MatchRequiredNode"         => "pattern match assertion (=>) not lowered yet; emitted as nil",
      "ModuleNode"                => "module declarations are not lowered yet; the body was emitted at top level",
      "MultiTargetNode"           => "multiple assignment target is not lowered yet; the binding was dropped",
      "MultiWriteNode"            => "multiple assignment not lowered yet; the value was emitted without the bindings",
      "NextNode"                  => "next with a value, or inside a nested expression, is not lowered yet",
      "NumberedReferenceReadNode" => "regex capture globals ($1) are not lowered yet; emitted as a bare identifier",
      "OrNode"                    => "emitted as a plain || expression; Ruby's short-circuit value semantics may differ at the edges",
      "RangeNode"                 => "ranges have no direct Crystal equivalent in this position; the endpoints were emitted separately, losing the range",
      "RegularExpressionNode"     => "regex literals are not lowered yet; the pattern was emitted as a string",
      "RescueNode"                => "rescue clause dropped; the exception will propagate",
      "RetryNode"                 => "retry has no Crystal equivalent; emitted as a no-op",
      "ReturnNode"                => "return inside a block is not lowered yet; Ruby's non-local return is not preserved",
      "SplatNode"                 => "splat in this position is not lowered yet; arguments were emitted without their spread",
      "SuperNode"                 => "super with explicit arguments is not lowered yet; emitted as children",
      "ForwardingSuperNode"       => "bare super is not lowered yet; parent method will not be called",
      "UnlessNode"                => "unless not lowered yet; condition and body were emitted as separate expressions so the body always runs",
      "UntilNode"                 => "until not lowered yet; condition and body were emitted as separate expressions",
      "WhileNode"                 => "while not lowered yet; condition and body were emitted as separate expressions",
      "WhenNode"                  => "when-clause emitted without its condition",
      "YieldNode"                 => "yield is not lowered yet; emitted as a call to the block parameter",
      # Not a Prism construct: emitted by a lowering pass rather than the
      # translator, so it carries the synthetic code T000.
      "CapabilityProbe"                   => "method_defined?/respond_to? cannot be answered by Crystal, which has no method introspection; the probe was emitted as true because the guarded branch is the one that matters. Review if the false branch carries behaviour you need",
      "DynamicSymbol"                     => "a runtime symbol conversion (an interpolated symbol, String#to_sym or String#intern) was lowered to a case lookup over the program's symbol literals. Matching values become real Symbols; a runtime value not present as a literal raises ArgumentError instead of creating a new Ruby symbol",
      "HoistedDef"                        => "a method definition was moved from a method body to its enclosing type, because Crystal only allows defs in a type body. This is what instance_eval of a literal definition does at runtime in Ruby; here it happens unconditionally at compile time",
      "ConditionalType"                   => "a class or module declaration was guarded by a condition and the guard was dropped: Crystal requires types to exist statically and cannot declare them conditionally. Ruby uses these guards for version compatibility, so the guarded branch is usually the one that matters",
      "ReservedNilQuestion"               => "the Ruby definition of nil? returned false unconditionally and was dropped: Crystal reserves nil? as a pseudo-method, and its built-in already answers false for every non-nil object, so the behaviour is unchanged",
      "ReservedMethod"                    => "this method name is reserved by Crystal and cannot be redefined. Renaming it would change what call sites mean, so it was left in place and will fail to compile; port it by hand",
      "MethodMissingMacro"                => "method_missing was translated into Crystal's macro method_missing(call) plus a helper method. Two gaps: the name arrives as a String rather than a Symbol, and a block passed to the missing method cannot be forwarded, so block-dependent bodies differ from Ruby",
      "IvarAnnotated"                     => "the instance variable is declared with a type supplied by tools/annotate.rb, because Crystal could not infer one from the code. The type comes from the compiler's own error message loop; review it, since an annotation asserts what inference could not prove",
      "AttributeRead"                     => "a bare reader call inside its own class was rewritten to the instance variable, because Crystal cannot infer the variable's type when the assignment reads it back through its own getter. not_nil! matches Ruby's nil-before-assignment semantics; review if the reader could legitimately be overridden",
      "AttributeWrite"                    => "a setter call on self inside #initialize was rewritten to a direct instance-variable assignment, because Crystal requires instance variables to be initialized there and does not count a setter call. Ruby would dispatch an overridden setter if a subclass defines one",
      "AttributeType"                     => "translated to Crystal's property/getter/setter, which declare the instance variable without a type. Crystal must infer that type from an assignment; if the class only assigns it through the setter, add an annotation (e.g. `@name : String?`). Legal but worth reviewing",
      "NilStripped"                       => "the instance variable is not assigned in #initialize, so Crystal infers it nilable; not_nil! was inserted because Ruby raises NoMethodError on the nil path anyway. Review if it can legitimately be nil here -- idiomatic Crystal would assign it in #initialize instead",
      "ArgumentCast"                      => "argument cast to the type the callee declares, because the inferred type was a wider union; Ruby resolves this at runtime, Crystal will raise if the branch is ever taken",
      "DefaultArgumentCast"               => "a default argument value was converted to the parameter's declared container type via __to_hash/__to_array, because the Ruby empty default was untyped while the observed signature narrowed the container; the conversion builds a new container, matching the empty default's value semantics",
      "IvarAssignmentCast"                => "cast on an assignment to an annotated instance variable, because the value's inferred union was wider than the declared type; Ruby narrows at runtime, Crystal will raise if the branch is ever taken",
      "DynamicDispatch"                   => "send/__send__/public_send dispatch on a method name that only exists at runtime; Crystal has no equivalent and this will not compile. Fix: replace with a direct call, a case on the name, or a macro. Ruby code that uses this usually needs a hand-written port",
      "RuntimeMetaprogramming"            => "runtime metaprogramming (define_method, instance_variable_get/set, instance_eval/eval, singleton methods, include/extend with a non-constant module) cannot be translated mechanically: Crystal has no runtime code evaluation and needs compile-time types. The containing method becomes a stub that raises, so the rest of the program still builds. Fix: hand-port; Crystal's `macro method_missing(call)` covers the common Ruby method_missing shape, but string eval has no equivalent",
      "IncompatibleRegex"                 => "the regex was rejected by Crystal's PCRE2 engine but is valid in Ruby's Onigmo; the pattern was emitted as a plain string, so any match against it will fail. Fix: rewrite the pattern for PCRE2, or back it with a Regex built at runtime",
      "RegexDotAllOption"                 => "Ruby's /m makes . match newlines; Crystal's MULTILINE means ^ and $ match line boundaries, and there is no DOTALL option. The flag was dropped, so the match semantics differ. Fix: rewrite the pattern with an explicit [sS] or a Regex.new with the right options",
      "CallOperatorWriteNode"             => "operator assignment on a call target (obj.attr += v, h[k] *= 2) is not lowered; only the value was emitted, so the read-modify-write is lost. Fix: lower to obj.attr = obj.attr + v",
      "InstanceVariableOrWriteNode"       => "instance variable or-assignment (@x ||= v) is not lowered; the value was emitted without the nil guard, so it overwrites an existing value. Fix: emit Crystal's @x ||= v",
      "BreakNode"                         => "break is not lowered yet; the loop body was emitted without it, so the loop will not exit early. Fix: map to Crystal::Break, including break with a value",
      "IndexOrWriteNode"                  => "indexed or-assignment (h[k] ||= v) is not lowered; the nil guard is lost. Fix: emit Crystal's h[k] ||= v",
      "InstanceVariableOperatorWriteNode" => "instance variable operator assignment (@x += v) is not lowered; the read-modify-write is lost. Fix: emit Crystal's @x += v",
      "CallAndWriteNode"                  => "operator assignment on a call target with a nil guard is not lowered; only the value was emitted",
      "IndexAndWriteNode"                 => "indexed and-assignment is not lowered; the nil guard is lost",
      "GlobalVariableWriteNode"           => "global variable assignment has no Crystal equivalent; the value was emitted without the binding",
      "GlobalVariableOperatorWriteNode"   => "global variable operator assignment has no Crystal equivalent",
      "ConstantPathWriteNode"             => "qualified constant assignment is not lowered; the value was emitted without its binding",
      "ForNode"                           => "for-loops are not lowered; Ruby's for does not create a new scope while Crystal's each does, so the body was emitted without the loop",
      "EmbeddedVariableNode"              => "backreference interpolation (#@ivar) is not lowered; the value was dropped",
      "XStringNode"                       => "backticks run a shell command; Crystal has backticks too but the semantics differ, so the body was emitted as a plain string",
      "TopLevelInclude"                   => "top-level include/extend mixes methods into main; Crystal only allows include inside a class or module, so it was dropped",
      "ProcParameterType"                 => "Proc parameter has no type in the source and none could be inferred from call sites or usage; defaulted to Int32, which is only correct for integer parameters",
      "BlockParameterType"                => "a captured block parameter had no type in the source and none could be inferred from call sites or usage; emitted as Railcar::Any, so operations on it may need a cast or a hand-written port",
      "TypeFallback"                      => "no type evidence at the call sites; fell back to Railcar::Any, which erases type information wherever this container is used",
      "EmptyCollectionLiteral"            => "empty collection literal with no inferable element type; Crystal needs [] of T, so this will not compile until a value is appended or the type is annotated",
      "StringAppend"                      => "Ruby's String#<< appends in place, so every alias of the string sees the change; Crystal strings are immutable, so the append was emitted as `x = x + ...`. Any other reference taken before this line keeps the old value",
      "StringMutation"                    => "Ruby's in-place String mutator (lstrip!/rstrip!/strip!/etc.) was emitted as reassignment to the local variable, because Crystal strings are immutable. Aliases of the string keep the old value, and a bang method's nil-on-no-change return value is not preserved",
      "ArrayMutation"                     => "Ruby's in-place Array mutator (flatten!/compact!/uniq!/etc.) was emitted as reassignment to the receiver, because Crystal arrays are reference types whose bang mutators are missing or differ. Aliases of the array keep the old value, and a bang method's nil-on-no-change return value is not preserved",
      "BareRaise"                         => "Ruby's bare `raise` re-raises the current exception ($!) when one is active; Crystal's raise requires an argument and has no $!, so outside a rescue clause it was emitted as raising a generic \"unhandled exception\"",
      "InstanceOf"                        => "Ruby's instance_of? tests exact class identity; Crystal has no instance_of?, so it was emitted as is_a?, which also matches instances of subclasses",
      "Autoload"                          => "Ruby's autoload defers loading a file until the constant is referenced; Crystal links code at compile time, so the registration was dropped. The constant must be required or defined statically",
      "RequireGuard"                      => "a Ruby begin/rescue around require was unwrapped and its rescue branch dropped: Crystal resolves require at compile time, so a missing library is a compile error rather than a catchable LoadError, and types cannot be declared inside begin/rescue. The guarded body runs unconditionally",
      "ClassIvar"                         => "a Ruby class-instance variable was emitted as a Crystal @@class variable, because Crystal does not allow instance variables on metaclasses. Crystal class variables are shared with subclasses while Ruby's class-instance variables are not; review if subclasses hold separate state",
      "DynamicRequire"                    => "a dynamic require call has no Crystal equivalent; it was treated as satisfied (true), because Crystal links code at compile time. Any file it would have loaded must be required statically",
      "ObjectNew"                         => "Object.new was lowered to Railcar::PlainObject.new because Crystal's Object cannot be instantiated directly: ancestry still includes Object, but the runtime class name is Railcar::PlainObject",
      "CapitalizedCall"                   => "a bare Ruby call whose name starts with a capital letter (e.g. BigDecimal(x)) was emitted as Name.new(args), because Crystal parses `Name(args)` as a type rather than a call. This is correct for Kernel-style constructors; a Ruby method actually named like a constant would not be called",
      "EnumerableInclude"                 => "Ruby's include Enumerable names no element type, while Crystal's Enumerable(T) requires one. Emitted as Enumerable(Railcar::Any), which erases the element type in blocks and results over this class; tighten T once `each`'s yield type is known",
      "CoreClassReopen"                   => "a top-level reopen of a Ruby core class was mapped to its Crystal counterpart (Integer->Int, Float->Float64, Numeric->Number, TrueClass/FalseClass->Bool, NilClass->Nil, and structs for Symbol/Time/Range). Ruby's separate TrueClass/FalseClass cannot be kept apart once both map to Bool, so methods added to either apply to both true and false",
      "ModulePrepend"                     => "Ruby's Module#prepend puts the module's methods ahead of the class's own methods; Crystal has no prepend and class methods always win over included modules. The call was emitted as a reopening of the target with the module included: methods the module adds are available, but methods it overrides will not be called. Hand-port the override chain if that behavior matters",
      "PrivateSend"                       => "a private or protected method is the literal target of send/public_send; Crystal cannot call such a method on an explicit receiver, so the definition was made public. Callers can now call it directly, whereas Ruby only allowed the send form",
      "CollectionTypeFallback"            => "Ruby's untyped collection constructor has no element type; Crystal's collection types require one, so it was emitted with Railcar::Any as the element type. Operations that rely on the specific element type may need a cast or a hand-written signature",
      "PrivateConstant"                   => "Ruby's private_constant hides a constant from external access; Crystal has no constant visibility, so the declaration was dropped and the constant is public. Internal references are unchanged, but external code could now reach it",
      "PrivateMethodVisibility"           => "Ruby changed a method's visibility after defining it (private_class_method/private_method and similar); Crystal sets visibility on the definition, so the declaration was dropped and the method stays public. Internal calls are unchanged, but external callers could now reach it",
    }

    # Marker severity for the machine-readable ledger. Kept explicit rather
    # than inferred from prose so the classification can be reviewed and tests
    # can pin representative kinds.
    SEMANTIC_DIVERGENCE = Set{
      "AndNode", "OrNode", "DynamicSymbol", "StringAppend", "StringMutation", "ArrayMutation", "BareRaise", "InstanceOf", "AttributeRead",
      "NilStripped", "ArgumentCast", "IvarAssignmentCast", "ClassIvar", "RegexDotAllOption",
      "IncompatibleRegex", "TopLevelInclude", "DynamicRequire", "Autoload",
      "RequireGuard", "XStringNode", "ProcParameterType", "BlockParameterType",
      "TypeFallback", "MethodMissingMacro", "HoistedDef", "ConditionalType",
      "ObjectNew", "CapitalizedCall", "EnumerableInclude", "CoreClassReopen",
      "PrivateSend", "CollectionTypeFallback", "PrivateConstant",
      "PrivateMethodVisibility", "ModulePrepend", "AttributeWrite",
      "CapabilityProbe", "ReservedNilQuestion", "IvarAnnotated", "AttributeType",
      "GlobalVariableReadNode", "ClassVariableReadNode", "ClassVariableWriteNode",
      "NumberedReferenceReadNode", "EmbeddedVariableNode", "WhenNode",
      "YieldNode", "RescueNode", "EnsureNode", "RetryNode", "ReturnNode",
      "ForNode", "SplatNode", "SuperNode", "ForwardingSuperNode",
      "LocalVariableAndWriteNode", "LocalVariableOrWriteNode",
      "CallOperatorWriteNode", "InstanceVariableOrWriteNode", "BreakNode",
      "IndexOrWriteNode", "InstanceVariableOperatorWriteNode", "CallAndWriteNode",
      "IndexAndWriteNode", "GlobalVariableWriteNode",
      "GlobalVariableOperatorWriteNode", "ConstantPathWriteNode",
      "CallOperatorWriteNode", "BlockArgumentNode", "CaseMatchNode", "InNode",
      "ArrayPatternNode", "HashPatternNode", "CapturePatternNode",
      "MatchPredicateNode", "MatchRequiredNode", "ImplicitNode",
      "MatchRequiredNode", "LocalVariableTargetNode", "MultiTargetNode",
      "MultiWriteNode", "WhenNode", "NextNode", "RangeNode",
    }.to_set

    COMPILE_BLOCKER = Set{
      "ReservedMethod", "DynamicDispatch", "RuntimeMetaprogramming",
      "EmptyCollectionLiteral", "YieldNode", "ForNode", "SuperNode",
      "ForwardingSuperNode", "SplatNode", "ConstantWriteNode",
      "ConstantPathWriteNode", "CallOperatorWriteNode",
      "InstanceVariableOrWriteNode", "IndexOrWriteNode",
      "InstanceVariableOperatorWriteNode", "CallAndWriteNode",
      "IndexAndWriteNode", "GlobalVariableWriteNode",
      "GlobalVariableOperatorWriteNode", "MultiWriteNode", "MultiTargetNode",
      "LocalVariableTargetNode", "LocalVariableAndWriteNode",
      "LocalVariableOrWriteNode", "BlockArgumentNode", "UnlessNode",
      "UntilNode", "WhileNode", "RescueNode", "EnsureNode", "RetryNode",
      "ReturnNode", "EmbeddedVariableNode", "CaseMatchNode", "InNode",
      "ArrayPatternNode", "HashPatternNode", "CapturePatternNode",
      "MatchPredicateNode", "MatchRequiredNode", "ImplicitNode",
      "NumberedReferenceReadNode",
    }.to_set

    def self.kind_for(node_type : String) : String
      if COMPILE_BLOCKER.includes?(node_type)
        "compile_blocker"
      elsif SEMANTIC_DIVERGENCE.includes?(node_type)
        "semantic_divergence"
      else
        "approximation"
      end
    end

    DEFAULT_REASON = "no handler implemented for this node type; emitted its children as a sequence"

    def self.reason_for(node_type : String) : String
      REASONS[node_type]? || DEFAULT_REASON
    end

    # Prism node type name => numeric id, for building the stable marker code.
    NODE_TYPE_IDS = begin
      ids = {} of String => Int32
      Prism::NodeType.each { |member| ids[member.to_s] = member.value.to_i }
      ids
    end

    def self.code_for(node_type : String) : String
      if id = NODE_TYPE_IDS[node_type]?
        "T%03d" % id
      else
        # Synthetic note from a lowering pass, not a Prism node type.
        "T000"
      end
    end

    # --- Registry ---

    # Notes collected during the current translation, in discovery order.
    @@notes = [] of Note

    # Crystal AST node (by object id) => the note that applies to it. Used by
    # the comment emitter to place each marker next to the code it describes.
    @@by_node = {} of UInt64 => Array(Note)

    def self.reset : Nil
      @@notes.clear
      @@by_node.clear
    end

    def self.all : Array(Note)
      @@notes
    end

    def self.empty? : Bool
      @@notes.empty?
    end

    def self.record(node_type : String, file : String, line : Int32, column : Int32) : Note
      note = Note.new(
        code: code_for(node_type),
        node_type: node_type,
        file: file.empty? ? "<unknown>" : file,
        line: line,
        column: column,
        reason: reason_for(node_type),
      )
      @@notes << note
      note
    end

    # Attach a note to the Crystal node emitted in its place, so the emitter
    # can put the comment right above it.
    #
    # Tags go on the first concrete (non-Expressions) node: transformer passes
    # flatten nested Expressions by splicing their children into the parent,
    # which discards the wrapper object and any note attached to it.
    def self.tag(crystal_node : Crystal::ASTNode, note : Note) : Nil
      target = anchor_for(crystal_node)
      key = target.object_id
      (@@by_node[key] ||= [] of Note) << note
    end

    private def self.anchor_for(node : Crystal::ASTNode) : Crystal::ASTNode
      current = node
      32.times do
        break unless current.is_a?(Crystal::Expressions)
        first = current.expressions.find { |e| !e.is_a?(Crystal::Nop) }
        break unless first
        current = first
      end
      current
    end

    def self.notes_for(crystal_node : Crystal::ASTNode) : Array(Note)
      @@by_node[crystal_node.object_id]? || [] of Note
    end

    # One entry per distinct marker, ordered by frequency. This is the triage
    # list: fix from the top.
    def self.summary : Array({String, String, Int32, String})
      counts = Hash(String, {String, Int32, String}).new
      @@notes.each do |n|
        key = n.marker
        existing = counts[key]?
        counts[key] = {n.node_type, (existing.try(&.[1]) || 0) + 1, n.reason}
      end
      counts.map { |marker, (node_type, count, reason)|
        {marker, node_type, count, reason}
      }.sort_by { |e| -e[2] }
    end
  end
end
