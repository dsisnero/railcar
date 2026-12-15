# Prism AST node types — Crystal representations.
# Only a subset of the 151 node types are modelled as their own classes
# (the ones the translator handles). Everything else is captured as a
# GenericNode carrying its type_id, so the tree is always complete and the
# translator can report precisely which construct it degraded.

module Prism
  # Prism node type IDs, complete as of prism 1.8.2 (include/prism/ast.h,
  # enum pm_node_type). Keeping the full table means GenericNode can report
  # which construct it failed to translate instead of an opaque number.
  enum NodeType : UInt8
    AliasGlobalVariableNode           =   1
    AliasMethodNode                   =   2
    AlternationPatternNode            =   3
    AndNode                           =   4
    ArgumentsNode                     =   5
    ArrayNode                         =   6
    ArrayPatternNode                  =   7
    AssocNode                         =   8
    AssocSplatNode                    =   9
    BackReferenceReadNode             =  10
    BeginNode                         =  11
    BlockArgumentNode                 =  12
    BlockLocalVariableNode            =  13
    BlockNode                         =  14
    BlockParameterNode                =  15
    BlockParametersNode               =  16
    BreakNode                         =  17
    CallAndWriteNode                  =  18
    CallNode                          =  19
    CallOperatorWriteNode             =  20
    CallOrWriteNode                   =  21
    CallTargetNode                    =  22
    CapturePatternNode                =  23
    CaseMatchNode                     =  24
    CaseNode                          =  25
    ClassNode                         =  26
    ClassVariableAndWriteNode         =  27
    ClassVariableOperatorWriteNode    =  28
    ClassVariableOrWriteNode          =  29
    ClassVariableReadNode             =  30
    ClassVariableTargetNode           =  31
    ClassVariableWriteNode            =  32
    ConstantAndWriteNode              =  33
    ConstantOperatorWriteNode         =  34
    ConstantOrWriteNode               =  35
    ConstantPathAndWriteNode          =  36
    ConstantPathNode                  =  37
    ConstantPathOperatorWriteNode     =  38
    ConstantPathOrWriteNode           =  39
    ConstantPathTargetNode            =  40
    ConstantPathWriteNode             =  41
    ConstantReadNode                  =  42
    ConstantTargetNode                =  43
    ConstantWriteNode                 =  44
    DefNode                           =  45
    DefinedNode                       =  46
    ElseNode                          =  47
    EmbeddedStatementsNode            =  48
    EmbeddedVariableNode              =  49
    EnsureNode                        =  50
    FalseNode                         =  51
    FindPatternNode                   =  52
    FlipFlopNode                      =  53
    FloatNode                         =  54
    ForNode                           =  55
    ForwardingArgumentsNode           =  56
    ForwardingParameterNode           =  57
    ForwardingSuperNode               =  58
    GlobalVariableAndWriteNode        =  59
    GlobalVariableOperatorWriteNode   =  60
    GlobalVariableOrWriteNode         =  61
    GlobalVariableReadNode            =  62
    GlobalVariableTargetNode          =  63
    GlobalVariableWriteNode           =  64
    HashNode                          =  65
    HashPatternNode                   =  66
    IfNode                            =  67
    ImaginaryNode                     =  68
    ImplicitNode                      =  69
    ImplicitRestNode                  =  70
    InNode                            =  71
    IndexAndWriteNode                 =  72
    IndexOperatorWriteNode            =  73
    IndexOrWriteNode                  =  74
    IndexTargetNode                   =  75
    InstanceVariableAndWriteNode      =  76
    InstanceVariableOperatorWriteNode =  77
    InstanceVariableOrWriteNode       =  78
    InstanceVariableReadNode          =  79
    InstanceVariableTargetNode        =  80
    InstanceVariableWriteNode         =  81
    IntegerNode                       =  82
    InterpolatedMatchLastLineNode     =  83
    InterpolatedRegularExpressionNode =  84
    InterpolatedStringNode            =  85
    InterpolatedSymbolNode            =  86
    InterpolatedXStringNode           =  87
    ItLocalVariableReadNode           =  88
    ItParametersNode                  =  89
    KeywordHashNode                   =  90
    KeywordRestParameterNode          =  91
    LambdaNode                        =  92
    LocalVariableAndWriteNode         =  93
    LocalVariableOperatorWriteNode    =  94
    LocalVariableOrWriteNode          =  95
    LocalVariableReadNode             =  96
    LocalVariableTargetNode           =  97
    LocalVariableWriteNode            =  98
    MatchLastLineNode                 =  99
    MatchPredicateNode                = 100
    MatchRequiredNode                 = 101
    MatchWriteNode                    = 102
    MissingNode                       = 103
    ModuleNode                        = 104
    MultiTargetNode                   = 105
    MultiWriteNode                    = 106
    NextNode                          = 107
    NilNode                           = 108
    NoKeywordsParameterNode           = 109
    NumberedParametersNode            = 110
    NumberedReferenceReadNode         = 111
    OptionalKeywordParameterNode      = 112
    OptionalParameterNode             = 113
    OrNode                            = 114
    ParametersNode                    = 115
    ParenthesesNode                   = 116
    PinnedExpressionNode              = 117
    PinnedVariableNode                = 118
    PostExecutionNode                 = 119
    PreExecutionNode                  = 120
    ProgramNode                       = 121
    RangeNode                         = 122
    RationalNode                      = 123
    RedoNode                          = 124
    RegularExpressionNode             = 125
    RequiredKeywordParameterNode      = 126
    RequiredParameterNode             = 127
    RescueModifierNode                = 128
    RescueNode                        = 129
    RestParameterNode                 = 130
    RetryNode                         = 131
    ReturnNode                        = 132
    SelfNode                          = 133
    ShareableConstantNode             = 134
    SingletonClassNode                = 135
    SourceEncodingNode                = 136
    SourceFileNode                    = 137
    SourceLineNode                    = 138
    SplatNode                         = 139
    StatementsNode                    = 140
    StringNode                        = 141
    SuperNode                         = 142
    SymbolNode                        = 143
    TrueNode                          = 144
    UndefNode                         = 145
    UnlessNode                        = 146
    UntilNode                         = 147
    WhenNode                          = 148
    WhileNode                         = 149
    XStringNode                       = 150
    YieldNode                         = 151
  end

  # Base AST node
  abstract class Node
    property location_start : UInt32 = 0
    property location_length : UInt32 = 0
    property node_id : UInt32 = 0
    property flags : UInt32 = 0

    # Convenience: extract source text for this node
    def source_text(source : String) : String
      source.byte_slice(location_start, location_length)
    end

    # Iterate over child nodes (override in subclasses)
    def children : Array(Node)
      [] of Node
    end

    # Walk all descendants depth-first
    def each_descendant(&block : Node -> _)
      children.each do |child|
        yield child
        child.each_descendant(&block)
      end
    end
  end

  # Fallback for node types we haven't mapped yet
  class GenericNode < Node
    property type_id : UInt8
    property child_nodes : Array(Node) = [] of Node

    def initialize(@type_id)
    end

    def children : Array(Node)
      child_nodes
    end
  end

  class ProgramNode < Node
    property locals : Array(String) = [] of String
    property statements : Node = GenericNode.new(0)

    def children : Array(Node)
      [statements]
    end
  end

  class StatementsNode < Node
    property body : Array(Node) = [] of Node

    def children : Array(Node)
      body
    end
  end

  class ClassNode < Node
    property locals : Array(String) = [] of String
    property constant_path : Node = GenericNode.new(0)
    property superclass : Node? = nil
    property body : Node? = nil
    property name : String = ""

    def children : Array(Node)
      nodes = [constant_path] of Node
      nodes << superclass.not_nil! if superclass
      nodes << body.not_nil! if body
      nodes
    end
  end

  class CallNode < Node
    property receiver : Node? = nil
    property name : String = ""
    property arguments : Node? = nil
    property block : Node? = nil

    # Prism::CallNodeFlags::SAFE_NAVIGATION = 0x04.
    def safe_navigation? : Bool
      (flags & 4_u32) != 0
    end

    def children : Array(Node)
      nodes = [] of Node
      nodes << receiver.not_nil! if receiver
      nodes << arguments.not_nil! if arguments
      nodes << block.not_nil! if block
      nodes
    end

    # Convenience: get argument nodes as an array
    def arg_nodes : Array(Node)
      if args = arguments.as?(ArgumentsNode)
        args.arguments
      else
        [] of Node
      end
    end
  end

  class ArgumentsNode < Node
    property arguments : Array(Node) = [] of Node

    def children : Array(Node)
      arguments
    end
  end

  class BlockNode < Node
    property locals : Array(String) = [] of String
    property parameters : Node? = nil
    property body : Node? = nil

    def children : Array(Node)
      nodes = [] of Node
      nodes << parameters.not_nil! if parameters
      nodes << body.not_nil! if body
      nodes
    end
  end

  class SymbolNode < Node
    property value : String = ""
  end

  class StringNode < Node
    property value : String = ""
  end

  class IntegerNode < Node
    property value : Int64 = 0
  end

  class FloatNode < Node
    property value : Float64 = 0.0
  end

  class MultiWriteNode < Node
    property lefts : Array(Node) = [] of Node
    property rest : Node? = nil
    property rights : Array(Node) = [] of Node
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      result = [] of Node
      result.concat(lefts)
      result << rest.not_nil! if rest
      result.concat(rights)
      result << value
      result
    end
  end

  class MultiTargetNode < Node
    property lefts : Array(Node) = [] of Node
    property rest : Node? = nil
    property rights : Array(Node) = [] of Node

    def children : Array(Node)
      result = [] of Node
      result.concat(lefts)
      result << rest.not_nil! if rest
      result.concat(rights)
      result
    end
  end

  class LocalVariableTargetNode < Node
    property name : String = ""
  end

  class InstanceVariableTargetNode < Node
    property name : String = ""
  end

  class ConstantTargetNode < Node
    property name : String = ""
  end

  # `class << self` -- a block of class-level definitions.
  class SingletonClassNode < Node
    property expression : Node = GenericNode.new(0)
    property body : Node? = nil

    def children : Array(Node)
      body ? [expression, body.not_nil!] : [expression]
    end
  end

  class AliasMethodNode < Node
    property new_name : Node = GenericNode.new(0)
    property old_name : Node = GenericNode.new(0)

    def children : Array(Node)
      [new_name, old_name]
    end
  end

  class LocalVariableOrWriteNode < Node
    property name : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class LocalVariableAndWriteNode < Node
    property name : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class CaseNode < Node
    property predicate : Node? = nil
    property conditions : Array(Node) = [] of Node
    property else_clause : Node? = nil

    def children : Array(Node)
      result = [] of Node
      result << predicate.not_nil! if predicate
      result.concat(conditions)
      result << else_clause.not_nil! if else_clause
      result
    end
  end

  class WhenNode < Node
    property conditions : Array(Node) = [] of Node
    property statements : Node? = nil

    def children : Array(Node)
      result = [] of Node
      result.concat(conditions)
      result << statements.not_nil! if statements
      result
    end
  end

  class BeginNode < Node
    property statements : Node? = nil
    property rescue_clause : Node? = nil
    property else_clause : Node? = nil
    property ensure_clause : Node? = nil

    def children : Array(Node)
      result = [] of Node
      result << statements.not_nil! if statements
      result << rescue_clause.not_nil! if rescue_clause
      result << else_clause.not_nil! if else_clause
      result << ensure_clause.not_nil! if ensure_clause
      result
    end
  end

  class RescueNode < Node
    property exceptions : Array(Node) = [] of Node
    property reference : Node? = nil
    property statements : Node? = nil
    property subsequent : Node? = nil

    def children : Array(Node)
      result = [] of Node
      result.concat(exceptions)
      result << reference.not_nil! if reference
      result << statements.not_nil! if statements
      result << subsequent.not_nil! if subsequent
      result
    end
  end

  class EnsureNode < Node
    property statements : Node? = nil

    def children : Array(Node)
      statements ? [statements.not_nil!] : [] of Node
    end
  end

  class WhileNode < Node
    property predicate : Node = GenericNode.new(0)
    property statements : Node? = nil

    def children : Array(Node)
      statements ? [predicate, statements.not_nil!] : [predicate]
    end
  end

  class UntilNode < Node
    property predicate : Node = GenericNode.new(0)
    property statements : Node? = nil

    def children : Array(Node)
      statements ? [predicate, statements.not_nil!] : [predicate]
    end
  end

  class NextNode < Node
    property arguments : Node? = nil

    def children : Array(Node)
      arguments ? [arguments.not_nil!] : [] of Node
    end
  end

  class BreakNode < Node
    property arguments : Node? = nil

    def children : Array(Node)
      arguments ? [arguments.not_nil!] : [] of Node
    end
  end

  class YieldNode < Node
    property arguments : Node? = nil

    def children : Array(Node)
      arguments ? [arguments.not_nil!] : [] of Node
    end
  end

  class IndexOrWriteNode < Node
    property receiver : Node? = nil
    property arguments : Node? = nil
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      result = [] of Node
      result << receiver.not_nil! if receiver
      result << arguments.not_nil! if arguments
      result << value
      result
    end
  end

  class IndexOperatorWriteNode < Node
    property receiver : Node? = nil
    property arguments : Node? = nil
    property operator : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      result = [] of Node
      result << receiver.not_nil! if receiver
      result << arguments.not_nil! if arguments
      result << value
      result
    end
  end

  class CallOperatorWriteNode < Node
    property receiver : Node? = nil
    property read_name : String = ""
    property operator : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      result = [] of Node
      result << receiver.not_nil! if receiver
      result << value
      result
    end
  end

  class InstanceVariableOrWriteNode < Node
    property name : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class InstanceVariableOperatorWriteNode < Node
    property name : String = ""
    property operator : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  # `self.name = ...` -- the target of an attribute write, as a bare name.
  class CallTargetNode < Node
    property receiver : Node = GenericNode.new(0)
    property name : String = ""

    def children : Array(Node)
      [receiver]
    end
  end

  class NumberedReferenceReadNode < Node
    property number : UInt32 = 0
  end

  class ClassVariableReadNode < Node
    property name : String = ""
  end

  class ClassVariableWriteNode < Node
    property name : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class ClassVariableOrWriteNode < Node
    property name : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class ClassVariableOperatorWriteNode < Node
    property name : String = ""
    property operator : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class ForwardingSuperNode < Node
    property block : Node? = nil

    def children : Array(Node)
      block ? [block.not_nil!] : [] of Node
    end
  end

  class SuperNode < Node
    property arguments : Node? = nil
    property block : Node? = nil

    def children : Array(Node)
      result = [] of Node
      result << arguments.not_nil! if arguments
      result << block.not_nil! if block
      result
    end
  end

  class SplatNode < Node
    property expression : Node? = nil

    def children : Array(Node)
      expression ? [expression.not_nil!] : [] of Node
    end
  end

  class ImplicitRestNode < Node
  end

  class RegularExpressionNode < Node
    property unescaped : String = ""
  end

  class InterpolatedRegularExpressionNode < Node
    property parts : Array(Node) = [] of Node

    def children : Array(Node)
      parts
    end
  end

  # `&:method` -- the block shorthand, whose argument is a symbol.
  class DefinedNode < Node
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class InterpolatedSymbolNode < Node
    property parts : Array(Node) = [] of Node

    def children : Array(Node)
      parts
    end
  end

  # __FILE__ and __LINE__ carry their value in the node: the filepath string and
  # the source location respectively.
  class SourceFileNode < Node
    property filepath : String = ""
  end

  class SourceLineNode < Node
  end

  class BlockArgumentNode < Node
    property expression : Node? = nil

    def children : Array(Node)
      expression ? [expression.not_nil!] : [] of Node
    end
  end

  class BlockParametersNode < Node
    property parameters : Node? = nil
    property locals : Array(String) = [] of String
  end

  class ParametersNode < Node
    property requireds : Array(Node) = [] of Node
    property optionals : Array(Node) = [] of Node
    property rest : Node? = nil
    property posts : Array(Node) = [] of Node
    property keywords : Array(Node) = [] of Node
    property keyword_rest : Node? = nil
    property block : Node? = nil

    def children : Array(Node)
      result = [] of Node
      result.concat(requireds)
      result.concat(optionals)
      result << rest.not_nil! if rest
      result.concat(posts)
      result.concat(keywords)
      result << keyword_rest.not_nil! if keyword_rest
      result << block.not_nil! if block
      result
    end
  end

  class RequiredParameterNode < Node
    property name : String = ""
  end

  class OptionalParameterNode < Node
    property name : String = ""
    property default_value : Node = GenericNode.new(0)

    def children : Array(Node)
      [default_value]
    end
  end

  class RestParameterNode < Node
    property name : String = ""
  end

  class RequiredKeywordParameterNode < Node
    property name : String = ""
  end

  class OptionalKeywordParameterNode < Node
    property name : String = ""
    property default_value : Node = GenericNode.new(0)

    def children : Array(Node)
      [default_value]
    end
  end

  class KeywordRestParameterNode < Node
    property name : String = ""
  end

  class BlockParameterNode < Node
    property name : String = ""
  end

  class AndNode < Node
    property left : Node = GenericNode.new(0)
    property right : Node = GenericNode.new(0)

    def children : Array(Node)
      [left, right]
    end
  end

  class OrNode < Node
    property left : Node = GenericNode.new(0)
    property right : Node = GenericNode.new(0)

    def children : Array(Node)
      [left, right]
    end
  end

  class RescueModifierNode < Node
    property expression : Node = GenericNode.new(0)
    property rescue_expression : Node = GenericNode.new(0)

    def children : Array(Node)
      [expression, rescue_expression]
    end
  end

  class UnlessNode < Node
    property predicate : Node = GenericNode.new(0)
    property statements : Node? = nil
    property else_clause : Node? = nil

    def children : Array(Node)
      result = [predicate]
      result << statements.not_nil! if statements
      result << else_clause.not_nil! if else_clause
      result
    end
  end

  class ReturnNode < Node
    property arguments : Node? = nil

    def children : Array(Node)
      arguments ? [arguments.not_nil!] : [] of Node
    end
  end

  class ModuleNode < Node
    property constant_path : Node = GenericNode.new(0)
    property body : Node? = nil

    def children : Array(Node)
      body ? [constant_path, body.not_nil!] : [constant_path]
    end
  end

  class ConstantWriteNode < Node
    property name : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class GlobalVariableReadNode < Node
    property name : String = ""
  end

  class RangeNode < Node
    property left : Node? = nil
    property right : Node? = nil

    # Byte span of the ".." / "..." operator. Prism has no explicit exclusive
    # flag, so the translator reads the operator text to tell them apart.
    property operator_start : UInt32 = 0
    property operator_length : UInt32 = 0

    def children : Array(Node)
      result = [] of Node
      result << left.not_nil! if left
      result << right.not_nil! if right
      result
    end
  end

  class ArrayNode < Node
    property elements : Array(Node) = [] of Node

    def children : Array(Node)
      elements
    end
  end

  class HashNode < Node
    property elements : Array(Node) = [] of Node

    def children : Array(Node)
      elements
    end
  end

  class KeywordHashNode < Node
    property elements : Array(Node) = [] of Node

    def children : Array(Node)
      elements
    end
  end

  class AssocNode < Node
    property key : Node = GenericNode.new(0)
    property value_node : Node = GenericNode.new(0)

    def children : Array(Node)
      [key, value_node]
    end
  end

  class ConstantReadNode < Node
    property name : String = ""
  end

  class ConstantPathNode < Node
    property parent : Node? = nil
    property name : String = ""

    def children : Array(Node)
      parent ? [parent.not_nil!] : [] of Node
    end

    # Full path like "ActiveRecord::Migration"
    def full_path : String
      if p = parent
        case p
        when ConstantPathNode
          "#{p.full_path}::#{name}"
        when ConstantReadNode
          "#{p.name}::#{name}"
        else
          name
        end
      else
        name
      end
    end
  end

  class TrueNode < Node
  end

  class FalseNode < Node
  end

  class NilNode < Node
  end

  class DefNode < Node
    property name : String = ""
    property receiver : Node? = nil
    property parameters : Node? = nil
    property body : Node? = nil
    property locals : Array(String) = [] of String

    def children : Array(Node)
      nodes = [] of Node
      nodes << receiver.not_nil! if receiver
      nodes << parameters.not_nil! if parameters
      nodes << body.not_nil! if body
      nodes
    end
  end

  class ElseNode < Node
    property body : Node? = nil

    def children : Array(Node)
      body ? [body.not_nil!] : [] of Node
    end
  end

  class EmbeddedStatementsNode < Node
    property statements : Node? = nil

    def children : Array(Node)
      statements ? [statements.not_nil!] : [] of Node
    end
  end

  class InterpolatedStringNode < Node
    property parts : Array(Node) = [] of Node

    def children : Array(Node)
      parts
    end
  end

  class LambdaNode < Node
    property locals : Array(String) = [] of String
    property parameters : Node? = nil
    property body : Node? = nil

    def children : Array(Node)
      nodes = [] of Node
      nodes << parameters.not_nil! if parameters
      nodes << body.not_nil! if body
      nodes
    end
  end

  class IfNode < Node
    property condition : Node = GenericNode.new(0)
    property then_body : Node? = nil
    property else_clause : Node? = nil
    property ternary : Bool = false

    def children : Array(Node)
      nodes = [condition] of Node
      nodes << then_body.not_nil! if then_body
      nodes << else_clause.not_nil! if else_clause
      nodes
    end
  end

  class InstanceVariableReadNode < Node
    property name : String = ""
  end

  class InstanceVariableWriteNode < Node
    property name : String = ""
    property value : Node = GenericNode.new(0)

    def children : Array(Node)
      [value]
    end
  end

  class LocalVariableOperatorWriteNode < Node
    property name : String = ""
    property operator : String = ""
    property value : Node = GenericNode.new(0)
    property depth : UInt32 = 0

    def children : Array(Node)
      [value]
    end
  end

  class LocalVariableReadNode < Node
    property name : String = ""
    property depth : UInt32 = 0
  end

  class LocalVariableWriteNode < Node
    property name : String = ""
    property depth : UInt32 = 0
    property value : Node = GenericNode.new(0)
  end

  class ParenthesesNode < Node
    property body : Node? = nil

    def children : Array(Node)
      body ? [body.not_nil!] : [] of Node
    end
  end

  class SelfNode < Node
  end
end
