# Translates a complete Prism AST (from Ruby source) to a Crystal AST.
#
# This is a structural 1:1 translation — Ruby syntax to Crystal syntax.
# No Rails-specific transformations happen here. Those are applied as
# separate Crystal::Transformer filters afterward.
#
# The translation is mechanical: Prism::CallNode → Crystal::Call,
# Prism::DefNode → Crystal::Def, etc. Where Ruby and Crystal syntax
# diverge, this translator produces the closest Crystal equivalent.
#
# Source locations from Prism nodes are mapped onto Crystal AST nodes,
# enabling source maps, better error messages, and Crystal's
# TypeGuessVisitor (which requires locations on instance variables).

require "compiler/crystal/syntax"
require "../prism/bindings"
require "../prism/deserializer"
require "./translation_notes"

module Railcar
  class PrismTranslator
    # Guards recursive eval translation: `eval(eval(...))` is legal Ruby and
    # would otherwise recurse until the stack gives out. Class-level because
    # each nested translation constructs a new translator.
    @@eval_depth : Int32 = 0
    @@block_temp : Int32 = 0
    @@destructure_temp : Int32 = 0
    @@safe_nav_temp : Int32 = 0
    @@rescue_temp : Int32 = 0

    MAX_EVAL_DEPTH = 3

    @source : String
    @filename : String
    @line_offsets : Array(Int32)
    @nesting : Int32 = 0
    @rescue_vars = [] of String

    # Ruby lets a gem reopen a core class (`class Symbol; def to_liquid...`).
    # Crystal spells some of these differently or defines them as structs, so
    # the reopened definition needs the Crystal name and kind.
    CORE_REOPEN = {
      "Integer"    => {"Int", true},
      "Float"      => {"Float64", true},
      "Symbol"     => {"Symbol", true},
      "Time"       => {"Time", true},
      "Numeric"    => {"Number", true},
      "Range"      => {"Range", true},
      "TrueClass"  => {"Bool", true},
      "FalseClass" => {"Bool", true},
      "NilClass"   => {"Nil", true},
    } of String => {String, Bool}

    # Which Prism node type a generic (unmodelled) node is, by name.
    private def generic_node_name(node : Prism::GenericNode) : String
      return "Unknown" if node.type_id == 0
      Prism::NodeType.new(node.type_id).to_s
    rescue
      "NodeType#{node.type_id}"
    end

    def initialize(@source = "", @filename = "")
      @line_offsets = build_line_offsets(@source)
    end

    # Translate a Ruby source string to a Crystal AST
    def self.translate(source : String, filename : String = "") : Crystal::ASTNode
      prism_ast = Prism.parse(source)
      new(source, filename).translate(prism_ast)
    end

    # Constant interpolated symbols such as :"dynamic#{1 + 1}" are known at
    # translation time and can stay real Crystal symbols; only runtime values
    # fall back to the marked String approximation.
    private def constant_interpolated_symbol(node : Prism::InterpolatedSymbolNode) : String?
      out = String.build do |io|
        node.parts.each do |part|
          value = constant_string_value(part)
          return nil unless value
          io << value
        end
      end
      out
    end

    private def constant_string_value(node : Prism::Node) : String?
      case node
      when Prism::StringNode  then node.value
      when Prism::IntegerNode then node.value.to_s
      when Prism::FloatNode   then node.value.to_s
      when Prism::TrueNode    then "true"
      when Prism::FalseNode   then "false"
      when Prism::NilNode     then ""
      when Prism::EmbeddedStatementsNode
        statements = node.statements
        if statements.is_a?(Prism::StatementsNode) && statements.body.size == 1
          constant_string_value(statements.body[0])
        end
      when Prism::StatementsNode
        constant_string_value(node.body[0]) if node.body.size == 1
      when Prism::CallNode
        if node.receiver && node.arg_nodes.size == 1 && node.name.in?("+", "-", "*", "/")
          left = constant_integer(node.receiver.not_nil!)
          right = constant_integer(node.arg_nodes[0])
          if left && right && !(node.name == "/" && right == 0)
            value = case node.name
                    when "+" then left + right
                    when "-" then left - right
                    when "*" then left * right
                    else          left // right
                    end
            value.to_s
          end
        end
      end
    end

    private def constant_integer(node : Prism::Node) : Int64?
      case node
      when Prism::IntegerNode then node.value
      when Prism::CallNode
        if node.name == "-" && node.arg_nodes.empty? && (receiver = node.receiver)
          if value = constant_integer(receiver.not_nil!)
            -value
          end
        end
      end
    end

    # Build a table mapping line numbers to byte offsets.
    # Line 1 starts at offset 0; each subsequent line starts
    # after a newline character.
    private def build_line_offsets(source : String) : Array(Int32)
      offsets = [0]
      source.each_byte.with_index do |byte, index|
        offsets << (index + 1) if byte == '\n'.ord
      end
      offsets
    end

    # Convert a byte offset to a Crystal::Location (line, column).
    private def location_for(node : Prism::Node) : Crystal::Location
      offset = node.location_start.to_i32
      line = 1
      @line_offsets.each_with_index do |line_offset, i|
        if offset < line_offset
          break
        end
        line = i + 1
      end
      column = offset - @line_offsets[line - 1] + 1
      Crystal::Location.new(@filename, line, column)
    end

    # Set location on a Crystal node from a Prism node and return it.
    private def locate(crystal_node : Crystal::ASTNode, prism_node : Prism::Node) : Crystal::ASTNode
      crystal_node.location = location_for(prism_node)
      crystal_node
    end

    def translate(node : Prism::Node) : Crystal::ASTNode
      case node
      # --- Program structure ---
      when Prism::ProgramNode
        translate(node.statements)
      when Prism::StatementsNode
        # Ruby's `private` on its own line toggles visibility for everything
        # after it. Crystal's `private` is a per-definition modifier, so a bare
        # `private` line is not even valid syntax there. Track it and apply it
        # to the definitions that follow.
        visibility : Crystal::Visibility? = nil
        translated = [] of Crystal::ASTNode
        node.body.each do |statement|
          if (mode = bare_visibility(statement))
            visibility = mode
            translated << Crystal::Nop.new.as(Crystal::ASTNode)
          elsif (named = named_visibility(statement))
            mode, names = named
            apply_visibility(translated, mode, names)
            translated << Crystal::Nop.new.as(Crystal::ASTNode)
          else
            result = translate(statement)
            if visibility && result.is_a?(Crystal::Def)
              result = wrap_visibility(visibility.not_nil!, result.as(Crystal::Def))
            end
            translated << result
          end
        end

        if translated.size == 1
          translated[0]
        else
          locate(Crystal::Expressions.new(translated), node)
        end

        # --- Classes and methods ---
      when Prism::ClassNode
        superclass = node.superclass ? translate(node.superclass.not_nil!) : nil
        # Ruby's BasicObject is the minimal root; Crystal's implicit root plays
        # that role, so the superclass is simply omitted.
        if superclass.is_a?(Crystal::Path) &&
           superclass.as(Crystal::Path).names.last.in?("BasicObject", "Object")
          superclass = nil
        end
        @nesting += 1
        body = begin
          node.body ? translate(node.body.not_nil!) : Crystal::Nop.new
        ensure
          @nesting -= 1
        end
        class_path = translate_path(node)
        is_struct = false
        reopen_note : Notes::Note? = nil
        if @nesting == 0 && superclass.nil? && class_path.names.size == 1
          if mapping = CORE_REOPEN[class_path.names[0]]?
            class_path = Crystal::Path.new(mapping[0])
            is_struct = mapping[1]
            loc = location_for(node)
            reopen_note = Notes.record("CoreClassReopen", loc.filename.to_s,
              loc.line_number, loc.column_number)
          end
        end
        # `include Comparable` needs the including type as its argument, and
        # `Self` is not a valid constant inside an include -- so the class name
        # is baked in here, where it is known.
        resolve_generic_includes(body, class_path)
        definition = Crystal::ClassDef.new(
          class_path,
          body: body,
          superclass: superclass.as?(Crystal::ASTNode),
          struct: is_struct
        )
        if note = reopen_note
          Notes.tag(definition, note)
        end
        locate(definition, node)
      when Prism::DefNode
        body = node.body ? translate(node.body.not_nil!) : Crystal::Nop.new
        receiver = node.receiver ? translate(node.receiver.not_nil!) : nil
        params = build_def_args(node.parameters)
        block_arg = params[:block_arg]
        if block_name = params[:block_parameter]
          finder = BlockValueUse.new(block_name)
          finder.transform(body)
          if finder.used?
            # The block variable is called, stored or forwarded as a value:
            # Crystal can only pass it around if it is captured as a typed
            # Proc parameter (BlockParams fills in the type).
            block_arg = Crystal::Arg.new(block_name)
          else
            body = BodyBlock.new(block_name).transform(body)
          end
        end
        prelude = params[:prelude]
        unless prelude.empty?
          body = if existing = body.as?(Crystal::Expressions)
                   Crystal::Expressions.new(prelude + existing.expressions)
                 else
                   Crystal::Expressions.new(prelude + [body.as(Crystal::ASTNode)])
                 end
          body = locate(body, node)
        end
        crystal_def = Crystal::Def.new(node.name, params[:args],
          body: body,
          receiver: receiver,
          splat_index: params[:splat_index],
          block_arg: block_arg,
          double_splat: params[:double_splat])
        locate(crystal_def, node)

        # --- Method calls ---
      when Prism::CallNode
        translate_call(node)
      when Prism::ArgumentsNode
        # ArgumentsNode is typically unwrapped by the parent
        if node.arguments.size == 1
          translate(node.arguments[0])
        else
          locate(Crystal::Expressions.new(node.arguments.map { |a| translate(a) }), node)
        end
        # --- Blocks ---
      when Prism::BlockNode
        args, prelude = build_block_parameters(node.parameters)
        body = node.body ? translate(node.body.not_nil!) : Crystal::Nop.new
        body = Crystal::Expressions.new(prelude + [body.as(Crystal::ASTNode)]) unless prelude.empty?
        locate(Crystal::Block.new(args: args, body: body), node)

        # --- Lambdas ---
      when Prism::LambdaNode
        body = node.body ? translate(node.body.not_nil!) : Crystal::Nop.new
        # `node.locals` also contains locals assigned inside the lambda body;
        # only the declared parameters belong on the Proc's argument list.
        parameters = node.parameters
        if parameters.is_a?(Prism::BlockParametersNode)
          parameters = parameters.as(Prism::BlockParametersNode).parameters
        end
        built = build_def_args(parameters)
        unless built[:prelude].empty?
          body = if existing = body.as?(Crystal::Expressions)
                   Crystal::Expressions.new(built[:prelude] + existing.expressions)
                 else
                   Crystal::Expressions.new(built[:prelude] + [body.as(Crystal::ASTNode)])
                 end
        end
        definition = Crystal::Def.new("->", built[:args],
          body: body,
          splat_index: built[:splat_index],
          block_arg: built[:block_arg],
          double_splat: built[:double_splat])
        locate(Crystal::ProcLiteral.new(definition), node)

        # --- Literals ---
      when Prism::StringNode
        locate(Crystal::StringLiteral.new(node.value), node)
      when Prism::InterpolatedStringNode
        parts = node.parts.map do |part|
          case part
          when Prism::StringNode
            locate(Crystal::StringLiteral.new(part.value), part).as(Crystal::ASTNode)
          else
            translate(part)
          end
        end
        locate(Crystal::StringInterpolation.new(parts), node)

        # `#{...}` inside a string or regex. Handled on its own so interpolation
        # works in every container (string, regex, symbol, xstring) rather than
        # only the one that had a special case inlined.
      when Prism::EmbeddedStatementsNode
        translate_embedded_statements(node)
        # Crystal has no interpolated-symbol literal; a string converted with
        # to_sym is the same value.
        # `defined?` is a compile-time question in Ruby that Crystal answers with
        # different primitives depending on what is being asked.
      when Prism::DefinedNode
        translate_defined(node)
      when Prism::InterpolatedSymbolNode
        if folded = constant_interpolated_symbol(node)
          locate(Crystal::SymbolLiteral.new(folded), node)
        else
          parts = node.parts.map do |part|
            part.is_a?(Prism::StringNode) ? locate(Crystal::StringLiteral.new(part.as(Prism::StringNode).value), part).as(Crystal::ASTNode) : translate(part)
          end
          # Crystal symbols are compile-time constants. Route the interpolated
          # text through the runtime lookup over the program's symbol literals;
          # values outside that set raise rather than silently becoming Strings.
          note = record_note("DynamicSymbol", node)
          string = locate(Crystal::StringInterpolation.new(parts), node)
          result = locate(Crystal::Call.new(
            Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
            "__to_sym",
            [string] of Crystal::ASTNode), node)
          Notes.tag(result, note)
          result
        end
      when Prism::SourceFileNode
        # Prism is called without a filepath, so the node's own value is empty.
        # The translator knows which file it is reading, which is what Ruby's
        # __FILE__ means.
        filepath = @filename.empty? ? node.filepath : @filename
        locate(Crystal::StringLiteral.new(filepath), node)
      when Prism::SourceLineNode
        locate(Crystal::NumberLiteral.new(location_for(node).line_number.to_s), node)
      when Prism::SymbolNode
        locate(Crystal::SymbolLiteral.new(node.value), node)
      when Prism::IntegerNode
        locate(Crystal::NumberLiteral.new(node.value.to_s), node)
      when Prism::FloatNode
        locate(Crystal::NumberLiteral.new(node.value.to_s), node)
      when Prism::TrueNode
        locate(Crystal::BoolLiteral.new(true), node)
      when Prism::FalseNode
        locate(Crystal::BoolLiteral.new(false), node)
      when Prism::NilNode
        locate(Crystal::NilLiteral.new, node)
      when Prism::SelfNode
        locate(Crystal::Var.new("self"), node)
        # --- Variables ---
      when Prism::LocalVariableReadNode
        locate(Crystal::Var.new(node.name), node)
      when Prism::LocalVariableWriteNode
        locate(Crystal::Assign.new(
          locate(Crystal::Var.new(node.name), node),
          translate(node.value)
        ), node)
      when Prism::LocalVariableOperatorWriteNode
        locate(Crystal::OpAssign.new(
          locate(Crystal::Var.new(node.name), node),
          node.operator,
          translate(node.value)
        ), node)
      when Prism::InstanceVariableReadNode
        locate(Crystal::InstanceVar.new(node.name), node)
      when Prism::InstanceVariableWriteNode
        locate(Crystal::Assign.new(
          locate(Crystal::InstanceVar.new(node.name), node),
          translate(node.value)
        ), node)
        # --- Constants ---
      when Prism::ConstantReadNode
        # Ruby's abstract numeric classes have no bare Crystal equivalent; the
        # concrete type is what every use of them means.
        name = case node.name
               when "Integer"    then "Int32"
               when "Float"      then "Float64"
               when "Numeric"    then "Number"
               when "Regexp"     then "Regex"
               when "NilClass"   then "Nil"
               when "TrueClass"  then "Bool"
               when "FalseClass" then "Bool"
                 # Ruby's standard error root is Crystal's Exception.
               when "StandardError"     then "Exception"
               when "RuntimeError"      then "Exception"
               when "ZeroDivisionError" then "DivisionByZeroError"
               else                          node.name
               end
        locate(Crystal::Path.new(name), node)
      when Prism::ConstantPathNode
        locate(translate_constant_path(node), node)
      when Prism::GlobalVariableReadNode
        # The standard streams are globals in Ruby and constants in Crystal.
        mapped = case node.name
                 when "$stdout"             then "STDOUT"
                 when "$stderr"             then "STDERR"
                 when "$stdin"              then "STDIN"
                 when "$0", "$PROGRAM_NAME" then "PROGRAM_NAME"
                 else                            nil
                 end
        if mapped
          locate(Crystal::Path.new(mapped), node)
        else
          note = record_note("GlobalVariableReadNode", node)
          result = Crystal::Nop.new.as(Crystal::ASTNode)
          Notes.tag(result, note)
          result
        end
        # --- Collections ---
      when Prism::ArrayNode
        elements = [] of Crystal::ASTNode
        node.elements.each { |e| elements << translate(e) }
        locate(Crystal::ArrayLiteral.new(elements), node)
      when Prism::HashNode
        locate(translate_hash(node.elements), node)
      when Prism::KeywordHashNode
        locate(translate_hash(node.elements), node)
      when Prism::AssocNode
        # Standalone AssocNode shouldn't appear, but handle gracefully
        locate(Crystal::Expressions.new([
          translate(node.key).as(Crystal::ASTNode),
          translate(node.value_node).as(Crystal::ASTNode),
        ]), node)
      when Prism::AndNode
        locate(Crystal::And.new(translate(node.left), translate(node.right)), node)
      when Prism::OrNode
        locate(Crystal::Or.new(translate(node.left), translate(node.right)), node)
      when Prism::RescueModifierNode
        # `expr rescue fallback` is a begin/rescue in a single expression. Like
        # Ruby's bare rescue, Crystal's catches everything the runtime raises;
        # there is no StandardError in Crystal to narrow it to.
        rescue_node = Crystal::Rescue.new(translate(node.rescue_expression), nil, nil)
        locate(Crystal::ExceptionHandler.new(translate(node.expression), [rescue_node]), node)
      when Prism::UnlessNode
        cond = translate(node.predicate)
        then_body = node.statements ? translate(node.statements.not_nil!) : Crystal::Nop.new
        else_body = node.else_clause ? translate(node.else_clause.not_nil!) : nil
        locate(Crystal::Unless.new(cond, then_body, else_body), node)
      when Prism::ReturnNode
        locate(Crystal::Return.new(translate_return_arguments(node.arguments)), node)
      when Prism::RangeNode
        from = node.left ? translate(node.left.not_nil!) : Crystal::NilLiteral.new
        to = node.right ? translate(node.right.not_nil!) : Crystal::NilLiteral.new
        exclusive = source_slice(node.operator_start, node.operator_length).starts_with?("...")
        locate(Crystal::RangeLiteral.new(from, to, exclusive), node)

        # --- Control flow ---
      when Prism::IfNode
        cond = translate(node.condition)
        then_body = node.then_body ? translate(node.then_body.not_nil!) : Crystal::Nop.new
        else_body = if ec = node.else_clause
                      case ec
                      when Prism::ElseNode
                        ec.body ? translate(ec.body.not_nil!) : nil
                      else
                        translate(ec)
                      end
                    else
                      nil
                    end
        # Prism represents Ruby's ternary as an IfNode with no `if` keyword.
        # Crystal's If needs the ternary flag to print `cond ? a : b`; without
        # it `return cond ? a : b` becomes an unparseable `return if cond`.
        locate(Crystal::If.new(cond, then_body, else_body, node.ternary), node)
      when Prism::ElseNode
        node.body ? translate(node.body.not_nil!) : Crystal::Nop.new
        # `class << self` has no Crystal form, but its meaning for a port is
        # "these are class methods". The body is emitted with every definition
        # given a `self` receiver, which is how Crystal spells that.
      when Prism::SingletonClassNode
        body = node.body ? translate(node.body.not_nil!) : Crystal::Nop.new
        demote_to_class_methods(body)
        locate(body, node)

        # Ruby's `alias new old`. Crystal's `alias` keyword is for *type* aliases
        # only, so a method alias has to become a forwarding definition:
        #
        #   alias << add_row   =>   def <<(*args); add_row(*args); end
      when Prism::AliasMethodNode
        new_name = node.new_name.as?(Prism::SymbolNode)
        old_name = node.old_name.as?(Prism::SymbolNode)
        if new_name && old_name
          forwarding = locate(alias_forwarding(new_name.value, old_name.value), node).as(Crystal::ASTNode)
          if new_name.value == "to_s"
            # Crystal's printing protocol calls `to_s(io : IO)`. A splat
            # forwarding `to_s(*args)` would swallow that IO argument and try
            # to pass it to the aliased method (e.g. Table#render takes none).
            io_arg = Crystal::Arg.new("io", restriction: Crystal::Path.new("IO"))
            io_body = Crystal::Call.new(
              Crystal::Var.new("io"), "<<",
              [Crystal::Call.new(nil, "to_s").as(Crystal::ASTNode)] of Crystal::ASTNode)
            to_io = Crystal::Def.new("to_s", [io_arg], body: io_body,
              return_type: Crystal::Path.new("Nil"))
            locate(Crystal::Expressions.new([forwarding, to_io.as(Crystal::ASTNode)]), node)
          else
            forwarding
          end
        else
          note = record_note("AliasMethodNode", node)
          result = Crystal::Nop.new
          Notes.tag(result, note)
          result
        end

        # A clause reached on its own still translates to its statements, rather
        # than being reported as dropped.
      when Prism::EnsureNode
        node.statements ? translate(node.statements.not_nil!) : Crystal::Nop.new
        # --- Control flow with direct Crystal equivalents ---

      when Prism::CaseNode
        cond = node.predicate ? translate(node.predicate.not_nil!) : nil
        whens = [] of Crystal::When
        node.conditions.each do |branch|
          next unless branch.is_a?(Prism::WhenNode)
          w = branch.as(Prism::WhenNode)
          whens << Crystal::When.new(
            w.conditions.map { |c| translate_when_condition(c) },
            w.statements ? translate(w.statements.not_nil!) : nil)
        end
        else_body = case clause = node.else_clause
                    when Prism::ElseNode
                      clause.body ? translate(clause.body.not_nil!) : nil
                    when Nil
                      nil
                    else
                      translate(clause)
                    end
        locate(Crystal::Case.new(cond, whens, else_body, false), node)
      when Prism::BeginNode
        body = node.statements ? translate(node.statements.not_nil!) : Crystal::Nop.new
        rescues = [] of Crystal::Rescue
        if clause = node.rescue_clause
          link = clause
          while link
            rescue_node = link.as(Prism::RescueNode)
            types = rescue_node.exceptions.map { |e| translate(e) }
            # Crystal's Rescue takes the variable's *name*, not a node.
            name = case reference = rescue_node.reference
                   when Prism::LocalVariableTargetNode then reference.name
                   else
                     @@rescue_temp += 1
                     "__railcar_exc#{@@rescue_temp}"
                   end
            rescue_body = begin
              @rescue_vars << name
              begin
                rescue_node.statements ? translate(rescue_node.statements.not_nil!) : nil
              ensure
                @rescue_vars.pop
              end
            end
            rescues << Crystal::Rescue.new(
              rescue_body,
              types.empty? ? nil : types,
              name)
            link = rescue_node.subsequent
          end
        end
        else_body = case clause = node.else_clause
                    when Prism::ElseNode
                      clause.body ? translate(clause.body.not_nil!) : nil
                    when Nil then nil
                    else          translate(clause)
                    end
        ensure_body = case clause = node.ensure_clause
                      when Prism::EnsureNode
                        clause.statements ? translate(clause.statements.not_nil!) : nil
                      when Nil then nil
                      else          translate(clause)
                      end
        locate(Crystal::ExceptionHandler.new(body, rescues, else_body, ensure_body), node)
      when Prism::WhileNode
        body = node.statements ? translate(node.statements.not_nil!) : Crystal::Nop.new
        locate(Crystal::While.new(translate(node.predicate), body), node)
      when Prism::UntilNode
        body = node.statements ? translate(node.statements.not_nil!) : Crystal::Nop.new
        locate(Crystal::Until.new(translate(node.predicate), body), node)
      when Prism::NextNode
        locate(Crystal::Next.new(single_expression(node.arguments)), node)
      when Prism::BreakNode
        locate(Crystal::Break.new(single_expression(node.arguments)), node)
      when Prism::YieldNode
        exps = case arguments = node.arguments
               when Prism::ArgumentsNode then arguments.arguments.map { |a| translate(a) }
               when Nil                  then [] of Crystal::ASTNode
               else                           [translate(arguments)]
               end
        locate(Crystal::Yield.new(exps), node)

        # --- Operator assignment: all of these are native Crystal ---
      when Prism::LocalVariableOrWriteNode
        locate(Crystal::OpAssign.new(
          locate(Crystal::Var.new(node.name), node), "||",
          translate(node.value)), node)
      when Prism::LocalVariableAndWriteNode
        locate(Crystal::OpAssign.new(
          locate(Crystal::Var.new(node.name), node), "&&",
          translate(node.value)), node)
      when Prism::InstanceVariableOrWriteNode
        locate(Crystal::OpAssign.new(
          locate(Crystal::InstanceVar.new(node.name), node), "||",
          translate(node.value)), node)
      when Prism::InstanceVariableOperatorWriteNode
        locate(Crystal::OpAssign.new(
          locate(Crystal::InstanceVar.new(node.name), node), node.operator,
          translate(node.value)), node)
      when Prism::CallOperatorWriteNode
        target = if receiver = node.receiver
                   locate(Crystal::Call.new(translate(receiver), node.read_name), node)
                 else
                   locate(Crystal::Call.new(nil, node.read_name), node)
                 end
        locate(Crystal::OpAssign.new(target, node.operator, translate(node.value)), node)
      when Prism::IndexOrWriteNode
        locate(Crystal::OpAssign.new(index_target(node.receiver, node.arguments, node),
          "||", translate(node.value)), node)
      when Prism::IndexOperatorWriteNode
        locate(Crystal::OpAssign.new(index_target(node.receiver, node.arguments, node),
          node.operator, translate(node.value)), node)
        # $1..$9 read the last regex match's captures. Crystal keeps the match in
        # $~, so `$1` is `$~[1]`.
        # `self.attr` as an assignment target: a method call with no arguments,
        # which Crystal prints as `self.attr` and accepts on the left of `=`.
      when Prism::CallTargetNode
        # Prism names the writer (`a=`); Crystal's assignment syntax uses the
        # reader spelling, and its printer appends `=` for a name that ends in
        # one -- so the suffix is stripped here.
        name = node.name.ends_with?("=") ? node.name[0...-1] : node.name
        locate(Crystal::Call.new(translate(node.receiver), name), node)
      when Prism::NumberedReferenceReadNode
        capture = Crystal::Call.new(
          Crystal::Global.new("$~"), "[]",
          [Crystal::NumberLiteral.new(node.number.to_s).as(Crystal::ASTNode)])
        locate(capture, node)
      when Prism::ClassVariableReadNode
        locate(Crystal::ClassVar.new(node.name), node)
      when Prism::ClassVariableWriteNode
        locate(Crystal::Assign.new(
          locate(Crystal::ClassVar.new(node.name), node),
          translate(node.value)), node)
      when Prism::ClassVariableOrWriteNode
        locate(Crystal::OpAssign.new(
          locate(Crystal::ClassVar.new(node.name), node), "||",
          translate(node.value)), node)
      when Prism::ClassVariableOperatorWriteNode
        locate(Crystal::OpAssign.new(
          locate(Crystal::ClassVar.new(node.name), node), node.operator,
          translate(node.value)), node)
      when Prism::ModuleNode
        @nesting += 1
        body = begin
          node.body ? translate(node.body.not_nil!) : Crystal::Nop.new
        ensure
          @nesting -= 1
        end
        locate(Crystal::ModuleDef.new(constant_path_for(node.constant_path), body: body), node)
      when Prism::ConstantWriteNode
        if superclass = class_new_superclass(node.value)
          definition = Crystal::ClassDef.new(
            Crystal::Path.new(node.name),
            body: Crystal::Nop.new,
            superclass: superclass).as(Crystal::ASTNode)
          return locate(definition, node)
        end
        target = locate(Crystal::Path.new(node.name), node)
        locate(Crystal::Assign.new(target, translate(node.value)), node)

        # Crystal represents `super` as a call named "super", so both forms map
        # straight across. Dropping a bare `super` silently loses whatever the
        # parent initializer did, which is how every ivar in a subclass ends up
        # uninitialized.
      when Prism::ForwardingSuperNode
        locate(Crystal::Call.new(nil, "super"), node)
      when Prism::SuperNode
        args = case arguments = node.arguments
               when nil
                 [] of Crystal::ASTNode
               when Prism::ArgumentsNode
                 arguments.arguments.map { |a| translate(a) }
               else
                 [translate(arguments)]
               end
        call = Crystal::Call.new(nil, "super", args)
        # SuperNode is an explicit `super(...)` (including `super()` with zero
        # arguments); ForwardingSuperNode is bare `super`, which passes the
        # current method's arguments in both Ruby and Crystal.
        call.has_parentheses = true
        call.block = node.block ? translate(node.block.not_nil!).as(Crystal::Block) : nil
        locate(call, node)
      when Prism::MultiWriteNode
        translate_multi_write(node)
      when Prism::LocalVariableTargetNode
        locate(Crystal::Var.new(node.name), node)
      when Prism::InstanceVariableTargetNode
        locate(Crystal::InstanceVar.new(node.name), node)
      when Prism::ConstantTargetNode
        locate(Crystal::Path.new(node.name), node)
      when Prism::SplatNode
        expr = node.expression ? translate(node.expression.not_nil!) : Crystal::Var.new("")
        locate(Crystal::Splat.new(expr), node)
      when Prism::RegularExpressionNode
        translate_regex(node)
      when Prism::InterpolatedRegularExpressionNode
        translate_interpolated_regex(node)
        # --- Containers ---
      when Prism::ParenthesesNode
        if body = node.body
          expr = Crystal::Expressions.new([translate(body)] of Crystal::ASTNode)
          expr.keyword = Crystal::Expressions::Keyword::Paren
          locate(expr, node)
        else
          Crystal::Nop.new
        end
        # --- Generic fallback ---
      when Prism::GenericNode
        # No explicit handler. Emit the children as a sequence (the best
        # approximation available) and record what was lost, so the generated
        # code carries a TODO naming this construct. Never abort: partial
        # translation with a visible marker beats no output.
        type_name = generic_node_name(node)
        result = begin
          children = node.child_nodes
          if children.empty?
            Crystal::Nop.new
          elsif children.size == 1
            translate(children[0])
          else
            locate(Crystal::Expressions.new(children.map { |c| translate(c) }), node)
          end
        end
        note = record_note(type_name, node)
        Notes.tag(result, note)
        result
      else
        type_name = node.class.name.split("::").last
        note = record_note(type_name, node)
        result = Crystal::Nop.new
        Notes.tag(result, note)
        result
      end
    end

    # Ruby method names that are Crystal keywords. A bare call parses as the
    # keyword, while `self.name(...)` parses as an ordinary call. `asm` is
    # deliberately absent: it parses as inline assembly rather than failing
    # with a syntax error, which needs a different answer.
    CRYSTAL_KEYWORD_METHODS = %w[macro lib fun struct enum annotation abstract]

    RUNTIME_METAPROGRAMMING = %w[define_method define_singleton_method method_method
      instance_variable_get instance_variable_set
      instance_variables define_method
      instance_eval class_eval module_eval eval]

    private def metaprogramming_kind(name : String) : String?
      return "RuntimeMetaprogramming" if RUNTIME_METAPROGRAMMING.includes?(name)
      nil
    end

    # The ordinary call translation, without the metaprogramming check.
    private def translate_plain_call(node : Prism::CallNode) : Crystal::ASTNode
      receiver = node.receiver ? translate(node.receiver.not_nil!) : nil
      args = node.arg_nodes.map { |a| translate(a) }
      block = if prism_block = node.block
                prism_block.is_a?(Prism::BlockNode) ? translate(prism_block).as(Crystal::Block) : nil
              else
                nil
              end
      locate(Crystal::Call.new(receiver, node.name, args, block: block), node)
    end

    # Record that a construct could not be translated faithfully.
    private def record_note(type_name : String, node : Prism::Node) : Notes::Note
      loc = location_for(node)
      Notes.record(type_name, loc.filename.to_s, loc.line_number, loc.column_number)
    end

    # --- Call translation ---

    # Ruby's unary plus/minus on a literal (`+""`, `-""`) exist to return a
    # mutable or frozen copy. Crystal strings are always mutable and freezing is
    # not a language feature, so the operator is identity here.
    UNARY_LITERAL = %w[+@ -@]

    private def translate_call(node : Prism::CallNode) : Crystal::ASTNode
      # Ruby's bare `raise` inside a rescue re-raises the caught exception;
      # Crystal's raise requires the exception argument.
      if node.receiver.nil? && node.name == "raise" && node.arg_nodes.empty? &&
         node.block.nil?
        if rescue_var = @rescue_vars.last?
          return locate(Crystal::Call.new(nil, "raise",
            [Crystal::Var.new(rescue_var).as(Crystal::ASTNode)] of Crystal::ASTNode), node)
        else
          note = record_note("BareRaise", node)
          result = locate(Crystal::Call.new(nil, "raise",
            [Crystal::StringLiteral.new("unhandled exception").as(Crystal::ASTNode)] of Crystal::ASTNode), node)
          Notes.tag(result, note)
          return result
        end
      end

      # Ruby's `recv&.method(...)` returns nil without evaluating args or the
      # method when recv is nil. Lower to Crystal's `recv.try { |tmp| ... }`;
      # Crystal has no `&.` operator.
      if node.safe_navigation? && (nav_receiver_node = node.receiver)
        nav_receiver = translate(nav_receiver_node)
        @@safe_nav_temp += 1
        temp = Crystal::Var.new("__railcar_nav#{@@safe_nav_temp}")
        inner = translate_plain_call(node)
        if inner.is_a?(Crystal::Call)
          inner.as(Crystal::Call).obj = temp.as(Crystal::ASTNode)
          block = Crystal::Block.new(args: [temp], body: inner)
          try_call = Crystal::Call.new(nav_receiver, "try", block: block)
          return locate(try_call, node)
        end
      end

      # Ruby's `Regexp.last_match(n)` reads the most recent match; Crystal
      # exposes the same object as the `$~` global.
      if node.name == "last_match" && node.block.nil? &&
         (receiver = node.receiver).is_a?(Prism::ConstantReadNode) &&
         receiver.as(Prism::ConstantReadNode).name == "Regexp"
        capture = Crystal::Global.new("$~").as(Crystal::ASTNode)
        args = node.arg_nodes
        if args.empty?
          return locate(capture, node)
        elsif args.size == 1
          return locate(Crystal::Call.new(capture, "[]", [translate(args[0])]), node)
        end
      end

      # `Target.prepend(Mod)` mixes a module ahead of the target's own methods.
      # Crystal has no prepend; reopen the target and include the module. New
      # methods work, while overrides of existing methods lose to the class
      # body in Crystal, so the translation is marked.
      if node.name == "prepend" && node.block.nil? && node.arg_nodes.size == 1 &&
         (receiver = node.receiver) && (arg = node.arg_nodes[0])
        receiver_path = case receiver
                        when Prism::ConstantReadNode then Crystal::Path.new(receiver.as(Prism::ConstantReadNode).name)
                        when Prism::ConstantPathNode then translate_constant_path(receiver.as(Prism::ConstantPathNode))
                        end
        arg_path = case arg
                   when Prism::ConstantReadNode then Crystal::Path.new(arg.as(Prism::ConstantReadNode).name)
                   when Prism::ConstantPathNode then translate_constant_path(arg.as(Prism::ConstantPathNode))
                   end
        if receiver_path && arg_path
          include_node = Crystal::Include.new(arg_path).as(Crystal::ASTNode)
          reopening = Crystal::ClassDef.new(receiver_path,
            body: Crystal::Expressions.new([include_node]))
          note = record_note("ModulePrepend", node)
          Notes.tag(reopening, note)
          return locate(reopening, node)
        end
      elsif node.name == "prepend" && node.block.nil? && node.receiver.nil? &&
            node.arg_nodes.size == 1
        arg = node.arg_nodes[0]
        arg_path = case arg
                   when Prism::ConstantReadNode then Crystal::Path.new(arg.as(Prism::ConstantReadNode).name)
                   when Prism::ConstantPathNode then translate_constant_path(arg.as(Prism::ConstantPathNode))
                   end
        if arg_path
          include_node = Crystal::Include.new(arg_path).as(Crystal::ASTNode)
          note = record_note("ModulePrepend", node)
          Notes.tag(include_node, note)
          return locate(include_node, node)
        end
      end

      # `alias_method :new, :old` in a class body is the method form of Ruby's
      # `alias new old`; Crystal's `alias` is only for type aliases.
      if node.receiver.nil? && node.block.nil? && node.name == "alias_method" &&
         node.arg_nodes.size == 2
        names = node.arg_nodes.map do |name_arg|
          case name_arg
          when Prism::SymbolNode then name_arg.value
          when Prism::StringNode then name_arg.value
          end
        end
        if names.all? && names.size == 2
          return locate(alias_forwarding(names[0].not_nil!, names[1].not_nil!), node)
        end
      end

      # Ruby writes visibility inline as `private def name` / `protected def`.
      # Prism parses that as a call to `private` with the DefNode as its
      # argument; Crystal's form puts the modifier in front of the def.
      if node.receiver.nil? && node.block.nil? &&
         node.name.in?("private", "protected", "public")
        args = node.arg_nodes
        if args.size == 1 && args[0].is_a?(Prism::DefNode)
          mode = case node.name
                 when "private"   then Crystal::Visibility::Private
                 when "protected" then Crystal::Visibility::Protected
                 else                  Crystal::Visibility::Public
                 end
          translated = translate(args[0])
          if translated.is_a?(Crystal::Def)
            return locate(wrap_visibility(mode, translated.as(Crystal::Def)), node)
          end
        end
      end

      # `instance_eval`/`eval` with a *literal* source string is statically
      # known, so the Ruby inside it is translated and spliced in directly.
      # Crystal cannot evaluate strings at runtime, but it does not have to when
      # the string is right there.
      #
      # A dynamic argument cannot be handled this way: mustache builds its
      # source at runtime from the template, and no macro can see that. The
      # compile-time route for such code is a macro using `run` or `read_file`,
      # which is a port decision rather than a translation.
      if node.name.in?("instance_eval", "class_eval", "module_eval", "eval") &&
         (source_node = node.arg_nodes.first?) && source_node.is_a?(Prism::StringNode) &&
         @@eval_depth < MAX_EVAL_DEPTH
        begin
          @@eval_depth += 1
          inner = PrismTranslator.translate(source_node.as(Prism::StringNode).value, @filename)
          return locate(inner, node)
        ensure
          @@eval_depth -= 1
        end
      end

      # `define_method(:name) { body }` with a literal name is a plain
      # definition. A dynamic name cannot be lowered: Crystal has no runtime
      # method definition, and that stays marked.
      if node.name == "define_method" && node.block.is_a?(Prism::BlockNode) &&
         (name_node = node.arg_nodes.first?) && name_node.is_a?(Prism::SymbolNode)
        block = node.block.as(Prism::BlockNode)
        args = block.parameters.is_a?(Prism::BlockParametersNode) ? build_block_parameters(block.parameters)[0].map { |v| Crystal::Arg.new(v.name) } : [] of Crystal::Arg
        body = block.body ? translate(block.body.not_nil!) : Crystal::Nop.new
        return locate(Crystal::Def.new(name_node.as(Prism::SymbolNode).value, args, body: body), node)
      end

      # Capability probes. `String.method_defined?(:encode)` and friends guard
      # compatibility branches in Ruby; Crystal cannot introspect methods, and
      # the guarded branch is the one that matters, so the probe answers true.
      # Marked, because that is an assumption rather than a translation.
      # `respond_to?` maps to Crystal's responds_to?, which is real introspection
      # (compile-time, usable in conditions) -- only method_defined? has no
      # equivalent and needs a stub.
      if node.name == "method_defined?" && node.arg_nodes.size == 1
        note = record_note("CapabilityProbe", node)
        probe = locate(Crystal::BoolLiteral.new(true), node)
        Notes.tag(probe, note)
        return probe
      end

      # Crystal's responds_to? is a macro: the method name must be a literal
      # symbol. A runtime name (and a string spelling) cannot be answered by
      # Crystal, so dynamic probes answer true and stay marked; string
      # literals become the symbol responds_to? expects.
      if node.name == "respond_to?" && node.arg_nodes.size == 1
        arg = node.arg_nodes[0]
        if arg.is_a?(Prism::StringNode)
          receiver = node.receiver ? translate(node.receiver.not_nil!) : nil
          call = Crystal::Call.new(receiver, "responds_to?",
            [Crystal::SymbolLiteral.new(arg.as(Prism::StringNode).value).as(Crystal::ASTNode)])
          return locate(call, node)
        elsif !arg.is_a?(Prism::SymbolNode)
          note = record_note("CapabilityProbe", node)
          probe = locate(Crystal::BoolLiteral.new(true), node)
          Notes.tag(probe, note)
          return probe
        end
      end

      # `!x` is a real operator in Crystal, not a method on the receiver:
      # printing it as a call gives `x.!`, which does not parse.
      if node.name == "!" && node.arg_nodes.empty? && (receiver = node.receiver)
        return locate(Crystal::Not.new(translate(receiver)), node)
      end

      # Receivers whose type is visible here can be rewritten directly rather
      # than needing a shim: Range#last/#first are #end/#begin, and nil.to_a is
      # an empty array. Parentheses hide the range, so they are looked through.
      if node.name.in?("last", "first") && node.arg_nodes.empty? &&
         node.block.nil? && (receiver = node.receiver)
        range = case receiver
                when Prism::RangeNode then receiver
                when Prism::ParenthesesNode
                  # The parenthesised body is a StatementsNode holding the range.
                  body = receiver.as(Prism::ParenthesesNode).body
                  if body.is_a?(Prism::StatementsNode)
                    statements = body.as(Prism::StatementsNode).body
                    statements.size == 1 && statements[0].is_a?(Prism::RangeNode) ? statements[0] : nil
                  end
                end
        if range
          method = node.name == "last" ? "end" : "begin"
          return locate(Crystal::Call.new(translate(receiver), method), node)
        end
      end

      if node.name == "to_a" && node.arg_nodes.empty? &&
         node.receiver.is_a?(Prism::NilNode)
        return locate(Crystal::ArrayLiteral.new([] of Crystal::ASTNode,
          of: Crystal::Path.new("Nil")), node)
      end

      # `"name".to_sym` on a literal is a symbol known at compile time -- the
      # only way Crystal can produce one, since it has no runtime to_sym.
      # Ruby spells the same conversion `.intern`.
      if node.name.in?("to_sym", "intern") && node.arg_nodes.empty? &&
         (receiver = node.receiver) && receiver.is_a?(Prism::StringNode)
        return locate(Crystal::SymbolLiteral.new(receiver.as(Prism::StringNode).value), node)
      end

      # A runtime Symbol conversion cannot create new symbols in Crystal, but
      # a lookup over the symbol literals in the program covers the common
      # case where the value names one of them. Unknown values raise loudly.
      if node.name.in?("to_sym", "intern") && node.arg_nodes.empty? &&
         (receiver = node.receiver)
        converted = translate(receiver)
        note = record_note("DynamicSymbol", node)
        result = locate(Crystal::Call.new(
          Crystal::Path.new(["Railcar"]).as(Crystal::ASTNode),
          "__to_sym",
          [converted] of Crystal::ASTNode), node)
        Notes.tag(result, note)
        return result
      end

      if UNARY_LITERAL.includes?(node.name) && node.arg_nodes.empty?
        if (receiver = node.receiver)
          # On a string literal these exist only to return a mutable or frozen
          # copy; Crystal strings are always mutable, so it is identity.
          if receiver.is_a?(Prism::StringNode)
            return locate(Crystal::StringLiteral.new(receiver.as(Prism::StringNode).value), node)
          end

          # Otherwise it is a real unary operator. Crystal spells it as a
          # receiver-less call, not `x.-@`.
          operator = node.name[0].to_s
          return locate(Crystal::Call.new(translate(receiver), operator), node)
        end
      end

      # require/require_relative with a literal path is a top-level directive in
      # Crystal, not a method call. Emitting it as Crystal::Require keeps the
      # syntax (and the formatter) from turning it into `require("x")`.
      if node.name.in?("require", "require_relative") && node.receiver.nil? && node.block.nil?
        args = node.arg_nodes
        if args.size == 1 && (str = args[0]).is_a?(Prism::StringNode)
          require_node = Crystal::Require.new(str.as(Prism::StringNode).value)
          return locate(require_node, node)
        end
      end

      # `include`/`extend` are keywords in Crystal but ordinary calls in Ruby.
      # Emitting them as calls produces `include(Foo)`, which does not parse.
      if node.receiver.nil? && node.block.nil?
        if node.name.in?("include", "extend")
          args = node.arg_nodes
          if args.size == 1 &&
             (args[0].is_a?(Prism::ConstantReadNode) || args[0].is_a?(Prism::ConstantPathNode))
            path = constant_path_for(args[0])
            # Crystal's Comparable is generic and mixes in Self.
            if path.names == ["Comparable"]
              path = Crystal::Generic.new(Crystal::Path.new("Comparable"),
                [Crystal::Path.new("Self").as(Crystal::ASTNode)]).as(Crystal::ASTNode)
            end
            case node.name
            when "include" then return locate(Crystal::Include.new(path), node)
            when "extend"  then return locate(Crystal::Extend.new(path), node)
            end
          else
            # A module only known at runtime cannot be mixed in: Crystal needs
            # a constant. Emit the call and mark it so the containing method is
            # stubbed instead of failing to compile on include Anonymous.
            note = record_note("RuntimeMetaprogramming", node)
            result = translate_plain_call(node)
            Notes.tag(result, note)
            return result
          end
        end
      end

      # `SomeError = Class.new(Parent)` is handled as a class definition at the
      # constant write site. Any other `Class.new(...)` creates a class only at
      # runtime, which Crystal cannot do; mark it so the containing method is
      # stubbed instead of failing on the call expression.
      if node.name == "new" &&
         (receiver = node.receiver).is_a?(Prism::ConstantReadNode) &&
         receiver.as(Prism::ConstantReadNode).name == "Class"
        note = record_note("RuntimeMetaprogramming", node)
        result = translate_plain_call(node)
        Notes.tag(result, note)
        return result
      end

      # Runtime metaprogramming has no mechanical translation. Emit the call as
      # written -- it keeps the shape visible in the output -- and mark it so
      # the reader knows the file is expected to fail here and why.
      if (kind = metaprogramming_kind(node.name))
        note = record_note(kind, node)
        result = translate_plain_call(node)
        Notes.tag(result, note)
        return result
      end

      receiver = node.receiver ? translate(node.receiver.not_nil!) : nil

      # A bare call whose name is a Crystal keyword parses as the keyword --
      # `macro("P")` at the start of a statement is "can't define macro inside
      # def". A `self.` receiver makes it an ordinary call again, and the
      # definition `def macro(...)` inside a class parses either way, so the
      # prefix is the whole fix. Kramdown's man-page converter defines a method
      # called `macro` and calls it from `#inner`.
      if receiver.nil? && CRYSTAL_KEYWORD_METHODS.includes?(node.name)
        receiver = Crystal::Var.new("self")
      end

      args = node.arg_nodes.map { |a| translate(a) }

      # Separate keyword args from positional args
      positional = [] of Crystal::ASTNode
      named = [] of Crystal::NamedArgument

      args.each do |translated_arg|
        if translated_arg.is_a?(Crystal::HashLiteral) && is_keyword_hash?(node)
          # Keyword hash → named arguments
          translated_arg.entries.each do |entry|
            if entry.key.is_a?(Crystal::SymbolLiteral)
              named << Crystal::NamedArgument.new(
                entry.key.as(Crystal::SymbolLiteral).value,
                entry.value
              )
            else
              positional << translated_arg
            end
          end
        else
          positional << translated_arg
        end
      end

      # Handle block. Ruby's `&:method` shorthand becomes a block calling that
      # method on its implicit argument; dropping it silently compiled and
      # produced `nums.map` instead of `nums.map(&.to_s)`. A forwarded `&proc`
      # keeps its block_arg spelling, which Crystal also understands.
      block = nil
      block_arg = nil
      case prism_block = node.block
      when Prism::BlockNode
        block = translate(prism_block).as(Crystal::Block)
        if array_of_arrays?(node.receiver) && block.args.size > 1
          block = destructure_array_block(block)
        end
      when Prism::BlockArgumentNode
        argument = prism_block.as(Prism::BlockArgumentNode)
        if argument.expression.is_a?(Prism::SymbolNode)
          block = shorthand_block(argument)
        else
          block_arg = argument.expression.try { |expr| translate(expr) }
        end
      end

      call = Crystal::Call.new(
        receiver,
        node.name,
        positional,
        block: block,
        block_arg: block_arg,
        named_args: named.empty? ? nil : named
      )
      # Crystal's printer forces parentheses whenever a call has arguments
      # (to_s.cr: has_parentheses? || !args.empty?), so `puts(x)` is what this
      # AST renders as. Writing our own printer is the only way to change that;
      # the parens are valid, formatter-stable Crystal, so they stay.
      locate(call, node)
    end

    # The three shapes `defined?` actually takes in real code:
    #
    #   defined?(yield)   53 of Sequel's 136 occurrences: "was a block given?"
    #                     -- exactly what block_given? answers.
    #   defined?(CONST)   a constant-existence guard; Crystal resolves
    #                     constants statically, so the honest answer is true
    #                     when the port defines it, which it does here.
    #   defined?(super)   "does a parent method exist?" -- no Crystal
    #                     equivalent; assumed true and marked.
    private def translate_defined(node : Prism::DefinedNode) : Crystal::ASTNode
      inner = node.value

      if inner.is_a?(Prism::YieldNode) && inner.as(Prism::YieldNode).arguments.nil?
        return locate(Crystal::Call.new(nil, "block_given?"), node)
      end

      if inner.is_a?(Prism::ConstantReadNode) || inner.is_a?(Prism::ConstantPathNode) ||
         inner.is_a?(Prism::ForwardingSuperNode) || inner.is_a?(Prism::SuperNode)
        note = record_note("CapabilityProbe", node)
        result = locate(Crystal::BoolLiteral.new(true), node)
        Notes.tag(result, note)
        return result
      end

      note = record_note("DefinedNode", node)
      result = locate(Crystal::BoolLiteral.new(true), node)
      Notes.tag(result, note)
      result
    end

    # `[[1, 2]].each do |a, b|` yields one Array per iteration, while Crystal's
    # Array#map/each checks the block arity against one element. Destructure
    # the element explicitly in the block instead.
    private def array_of_arrays?(node : Prism::Node?) : Bool
      return false unless node.is_a?(Prism::ArrayNode)
      elements = node.as(Prism::ArrayNode).elements
      return false if elements.empty?
      elements.all? { |e| e.is_a?(Prism::ArrayNode) }
    end

    private def destructure_array_block(block : Crystal::Block) : Crystal::Block
      @@block_temp += 1
      temp = Crystal::Var.new("__pair#{@@block_temp}")
      prelude = [] of Crystal::ASTNode
      block.args.each_with_index do |arg, index|
        next if arg.name.empty?
        element = Crystal::Call.new(temp.clone, "[]", [
          Crystal::NumberLiteral.new(index.to_s).as(Crystal::ASTNode),
        ])
        prelude << Crystal::Assign.new(Crystal::Var.new(arg.name), element).as(Crystal::ASTNode)
      end
      body = if existing = block.body.as?(Crystal::Expressions)
               Crystal::Expressions.new(prelude + existing.expressions)
             else
               Crystal::Expressions.new(prelude + [block.body.as(Crystal::ASTNode)])
             end
      rebuilt = Crystal::Block.new(args: [temp], body: body)
      rebuilt.location = block.location
      rebuilt
    end

    # `&:to_s` -> a block whose body calls to_s on its argument. Binary
    # operator symbols (`&:+`, `&:*`, ...) need two parameters: Crystal's
    # `&.+` is unary plus and silently returns the wrong accumulator value
    # (e.g. `[1, 1].reduce(0, &.+)` returned 0 instead of 2).
    BINARY_BLOCK_OPERATORS = Set{
      "+", "-", "*", "/", "%", "**", "&", "|", "^", "<<", ">>",
      "<", "<=", ">", ">=", "==", "!=", "<=>", "=~", "!~",
    }

    private def shorthand_block(node : Prism::BlockArgumentNode) : Crystal::Block?
      expression = node.expression
      return nil unless expression.is_a?(Prism::SymbolNode)
      method_name = expression.as(Prism::SymbolNode).value
      if BINARY_BLOCK_OPERATORS.includes?(method_name)
        left = Crystal::Var.new("__arg0")
        right = Crystal::Var.new("__arg1")
        body = Crystal::Call.new(left, method_name, [right.as(Crystal::ASTNode)] of Crystal::ASTNode)
        Crystal::Block.new(args: [Crystal::Var.new("__arg0"), Crystal::Var.new("__arg1")],
          body: body.as(Crystal::ASTNode))
      else
        argument = Crystal::Var.new("__arg0")
        body = Crystal::Call.new(Crystal::Var.new("__arg0"), method_name)
        Crystal::Block.new(args: [argument], body: body.as(Crystal::ASTNode))
      end
    end

    # Check if the last argument is a keyword hash (common Rails pattern)
    private def is_keyword_hash?(node : Prism::CallNode) : Bool
      args = node.arg_nodes
      !args.empty? && args.last.is_a?(Prism::KeywordHashNode)
    end

    # Mark every definition in a `class << self` body as a class method.
    private def demote_to_class_methods(node : Crystal::ASTNode) : Nil
      case node
      when Crystal::Expressions
        node.expressions.each { |e| demote_to_class_methods(e) }
      when Crystal::Def
        node.receiver = Crystal::Var.new("self") if node.receiver.nil?
        demote_to_class_methods(node.body)
      when Crystal::Call
        # `class << self; attr_accessor :x; end` declares class-level
        # accessors. Crystal's ordinary property macros declare instance
        # members on the metaclass, which is invalid; the class_* macros use
        # `@@x` as intended.
        if node.obj.nil? && node.name.in?("attr_reader", "attr_writer", "attr_accessor", "attr")
          node.name = case node.name
                      when "attr_writer"   then "class_setter"
                      when "attr_accessor" then "class_property"
                      else                      "class_getter"
                      end
        end
      end
    end

    # A forwarding definition for Ruby's `alias new old` / `alias_method`.
    # Operator aliases such as `alias_method :eql?, :==` need an explicit self
    # receiver, because a bare `==(*args)` does not parse in Crystal.
    private def alias_forwarding(new_name : String, old_name : String) : Crystal::Def
      if old_name.matches?(/\A[A-Za-z_]/)
        forward = Crystal::Call.new(nil, old_name, [
          Crystal::Splat.new(Crystal::Var.new("args")).as(Crystal::ASTNode),
        ])
        return Crystal::Def.new(new_name, [Crystal::Arg.new("args")],
          body: forward, splat_index: 0)
      end

      if old_name.in?("[]", "[]?")
        forward = Crystal::Call.new(Crystal::Var.new("self").as(Crystal::ASTNode),
          old_name, [Crystal::Splat.new(Crystal::Var.new("args")).as(Crystal::ASTNode)])
        return Crystal::Def.new(new_name, [Crystal::Arg.new("args")],
          body: forward, splat_index: 0)
      end

      # Operator calls print infix, where a splat is not valid Crystal; use a
      # fixed argument for ordinary binary operator aliases (`==`, `<=>`, ...).
      other = Crystal::Arg.new("other")
      forward = Crystal::Call.new(Crystal::Var.new("self").as(Crystal::ASTNode),
        old_name, [Crystal::Var.new("other").as(Crystal::ASTNode)])
      Crystal::Def.new(new_name, [other], body: forward)
    end

    # `when *LIST` splats a collection into the clause. Crystal has no splat
    # there, but a predicate on the case subject does the same job:
    # `when *VALID` becomes `when .in?(VALID)`.
    private def translate_when_condition(node : Prism::Node) : Crystal::ASTNode
      if node.is_a?(Prism::ConstantReadNode)
        case node.as(Prism::ConstantReadNode).name
        when "TrueClass"  then return locate(Crystal::BoolLiteral.new(true), node)
        when "FalseClass" then return locate(Crystal::BoolLiteral.new(false), node)
        end
      end
      if node.is_a?(Prism::SplatNode)
        splat = node.as(Prism::SplatNode)
        if expression = splat.expression
          return Crystal::Call.new(
            Crystal::ImplicitObj.new, "in?", [translate(expression)])
        end
      end
      translate(node)
    end

    # A single expression from an optional ArgumentsNode (`next 1`, `break x`).
    private def single_expression(arguments : Prism::Node?) : Crystal::ASTNode?
      case arguments
      when Nil then nil
      when Prism::ArgumentsNode
        args = arguments.arguments
        return nil if args.empty?
        return translate(args[0]) if args.size == 1
        Crystal::Expressions.new(args.map { |a| translate(a) })
      else
        translate(arguments)
      end
    end

    # The `receiver[args]` call that an indexed operator assignment targets.
    private def index_target(receiver : Prism::Node?, arguments : Prism::Node?,
                             node : Prism::Node) : Crystal::ASTNode
      obj = receiver ? translate(receiver) : nil
      args = case arguments
             when Prism::ArgumentsNode then arguments.arguments.map { |a| translate(a) }
             when Nil                  then [] of Crystal::ASTNode
             else                           [translate(arguments)]
             end
      locate(Crystal::Call.new(obj, "[]", args), node)
    end

    # ReturnNode wraps its arguments in an ArgumentsNode; Crystal::Return takes
    # a single expression, so multiple values become a tuple-ish Expressions.
    private def translate_return_arguments(arguments : Prism::Node?) : Crystal::ASTNode?
      return nil unless arguments
      case arguments
      when Prism::ArgumentsNode
        args = arguments.arguments
        return nil if args.empty?
        return translate(args[0]) if args.size == 1
        Crystal::Expressions.new(args.map { |a| translate(a) })
      else
        translate(arguments)
      end
    end

    # Translate a constant path, preserving Ruby's leading `::` as Crystal's
    # `::`. The two languages both resolve relative to the enclosing namespace,
    # so `::Kramdown` and `Kramdown` inside `Kramdown::Parser` are different
    # constants. Prism marks the root with a ConstantPathNode whose parent is
    # nil.
    # Ruby exception classes with a different Crystal base type.
    CORE_CONSTANTS = {
      "StandardError" => "Exception",
    } of String => String

    private def translate_constant_path(node : Prism::ConstantPathNode) : Crystal::Path
      full = node.full_path
      # Ruby's numeric constants live on the concrete type in Crystal.
      full = "Float64::INFINITY" if full == "Float::INFINITY"
      full = "Float64::NAN" if full == "Float::NAN"
      full = CORE_CONSTANTS[full]? || full
      Crystal::Path.new(full.split("::"), global_constant?(node))
    end

    # `Foo = Class.new(Parent)` is Ruby's anonymous class assignment. When the
    # value is directly such a call, it is exactly a class definition with no
    # body; only the dynamic uses (variables, local classes) stay unmatched.
    private def class_new_superclass(value : Prism::Node) : Crystal::ASTNode?
      return unless value.is_a?(Prism::CallNode)
      call = value.as(Prism::CallNode)
      return unless call.name == "new" && call.block.nil? && call.arg_nodes.size == 1
      receiver = call.receiver
      return unless receiver.is_a?(Prism::ConstantReadNode) &&
                    receiver.as(Prism::ConstantReadNode).name == "Class"
      translate(call.arg_nodes[0])
    end

    private def global_constant?(node : Prism::ConstantPathNode) : Bool
      parent = node.parent
      parent.nil? || (parent.is_a?(Prism::ConstantPathNode) && global_constant?(parent))
    end

    private def constant_path_for(node : Prism::Node) : Crystal::Path
      case node
      when Prism::ConstantReadNode
        Crystal::Path.new(node.name)
      when Prism::ConstantPathNode
        translate_constant_path(node)
      else
        Crystal::Path.new("Anonymous")
      end
    end

    private def source_slice(start : UInt32, length : UInt32) : String
      return "" if length == 0
      return "" if start.to_i64 + length.to_i64 > @source.bytesize
      @source.byte_slice(start, length)
    end

    private def translate_embedded_statements(node : Prism::EmbeddedStatementsNode) : Crystal::ASTNode
      statements = node.statements
      return Crystal::StringLiteral.new("") unless statements

      case statements
      when Prism::StatementsNode
        return Crystal::StringLiteral.new("") if statements.body.empty?
        return translate(statements.body[0]) if statements.body.size == 1
        Crystal::Expressions.new(statements.body.map { |s| translate(s) })
      else
        translate(statements)
      end
    end

    # Ruby regex flags are not Crystal's: Ruby's /i and /x map directly, but
    # Ruby's /m means "dot matches newline" while Crystal's MULTILINE means
    # "^ and $ match line boundaries". Crystal exposes no DOTALL, so /m cannot
    # be represented; it is reported rather than approximated.
    REGEX_IGNORE_CASE =  4_u32
    REGEX_EXTENDED    =  8_u32
    REGEX_MULTI_LINE  = 16_u32

    private def regex_options(flags : UInt32, node : Prism::Node) : Regex::Options
      options = Regex::Options::None
      options |= Regex::Options::IGNORE_CASE if (flags & REGEX_IGNORE_CASE) != 0
      options |= Regex::Options::EXTENDED if (flags & REGEX_EXTENDED) != 0
      if (flags & REGEX_MULTI_LINE) != 0
        Notes.tag(Crystal::Nop.new, record_note("RegexDotAllOption", node))
      end
      options
    end

    private def translate_regex(node : Prism::RegularExpressionNode) : Crystal::ASTNode
      options = regex_options(node.flags, node)
      begin
        # Validate now: Crystal would reject the same pattern at compile time,
        # and a bad regex in one file should not stop the transpile.
        Regex.new(node.unescaped, options)
        locate(Crystal::RegexLiteral.new(Crystal::StringLiteral.new(node.unescaped), options), node)
      rescue
        # Ruby's regex dialect is Onigmo, Crystal's is PCRE2. A pattern that
        # only Onigmo accepts must not take the whole transpile down.
        note = record_note("IncompatibleRegex", node)
        result = locate(Crystal::StringLiteral.new(node.unescaped), node)
        Notes.tag(result, note)
        result
      end
    end

    # An interpolated regex is built at runtime: Regex.new(<string>).
    private def translate_interpolated_regex(node : Prism::InterpolatedRegularExpressionNode) : Crystal::ASTNode
      parts = node.parts.map { |part| translate(part) }
      str = Crystal::StringInterpolation.new(parts)
      call = Crystal::Call.new(Crystal::Path.new("Regex"), "new", [str.as(Crystal::ASTNode)])
      locate(call, node)
    end

    # `a, b = 1, 2` / `a, *rest = list`. Crystal has MultiAssign, so the targets
    # map directly; the right-hand ArrayLiteral is unpacked into values when
    # present, otherwise the single value is used as-is.
    private def translate_multi_write(node : Prism::MultiWriteNode) : Crystal::ASTNode
      targets = [] of Crystal::ASTNode
      node.lefts.each { |t| targets << multi_target(t) }
      if rest = node.rest
        targets << multi_target(rest)
      end
      node.rights.each { |t| targets << multi_target(t) }

      values = case value = node.value
               when Prism::ArrayNode
                 # `a, b = *list` arrives as an array holding one splat:
                 # the splatted value is destructured, not wrapped again.
                 elements = value.elements
                 if elements.size == 1 && elements[0].is_a?(Prism::SplatNode)
                   splat = elements[0].as(Prism::SplatNode)
                   [splat.expression ? translate(splat.expression.not_nil!) : Crystal::NilLiteral.new]
                 else
                   elements.map { |e| translate(e) }
                 end
               when Prism::SplatNode
                 # `a, b = *list` splats the value into the assignment; in
                 # Crystal it is plain destructuring of that one value.
                 splat = value.as(Prism::SplatNode)
                 [splat.expression ? translate(splat.expression.not_nil!) : Crystal::NilLiteral.new]
               else
                 [translate(value)]
               end

      # Nested destructuring `(c, d), e = [1, 2], 3` cannot be expressed as a
      # flat Crystal MultiAssign; bind each nested group to a temporary first
      # and unpack it in a follow-up assignment.
      if has_nested_target?(node)
        statements = [] of Crystal::ASTNode
        prism_targets = [] of Prism::Node
        prism_targets.concat(node.lefts)
        prism_targets << node.rest.not_nil! if node.rest
        prism_targets.concat(node.rights)
        emit_multi_assign(prism_targets, values, statements)
        return locate(Crystal::Expressions.new(statements), node)
      end

      # Crystal forbids multiple assignment to constants. Ruby's meaning is
      # sequential, so split it into individual assignments when the shapes
      # line up, and leave the marker path otherwise.
      if node.lefts.any? { |t| t.is_a?(Prism::ConstantTargetNode) } && node.rest.nil?
        if values.size == targets.size
          pairs = [] of Crystal::ASTNode
          targets.each_with_index do |target, index|
            pairs << Crystal::Assign.new(target, values[index]).as(Crystal::ASTNode)
          end
          return Crystal::Expressions.new(pairs)
        end

        # `A, B = expr` with one value: Ruby destructures the result. Crystal
        # cannot multiple-assign to constants at all, so bind a temporary first.
        if values.size == 1
          temp = Crystal::Var.new("__railcar_multi")
          statements = [] of Crystal::ASTNode
          statements << Crystal::Assign.new(temp.clone, values[0]).as(Crystal::ASTNode)
          targets.each_with_index do |target, index|
            index_node = Crystal::NumberLiteral.new(index.to_s).as(Crystal::ASTNode)
            element = Crystal::Call.new(temp.clone, "[]", [index_node])
            statements << Crystal::Assign.new(target, element).as(Crystal::ASTNode)
          end
          return Crystal::Expressions.new(statements)
        end
      end

      assign = locate(Crystal::MultiAssign.new(targets, values), node)

      # Crystal collects a splat target as a Tuple; Ruby collects an Array.
      # Restore Array semantics with a follow-up conversion, which matters as
      # soon as the variable is inspected or mutated.
      if (rest = node.rest).is_a?(Prism::SplatNode) &&
         (expr = rest.as(Prism::SplatNode).expression).is_a?(Prism::LocalVariableTargetNode)
        name = expr.as(Prism::LocalVariableTargetNode).name
        var = Crystal::Var.new(name)
        return Crystal::Expressions.new([
          assign,
          Crystal::Assign.new(Crystal::Var.new(name), Crystal::Call.new(var, "to_a")),
        ] of Crystal::ASTNode)
      end

      assign
    end

    private def has_nested_target?(node : Prism::MultiWriteNode) : Bool
      return true if node.lefts.any? { |t| nested_target?(t) }
      return true if node.rights.any? { |t| nested_target?(t) }
      if rest = node.rest
        return true if nested_target?(rest)
      end
      false
    end

    private def nested_target?(node : Prism::Node) : Bool
      case node
      when Prism::MultiTargetNode then true
      when Prism::SplatNode
        (expr = node.expression) ? nested_target?(expr) : false
      else
        false
      end
    end

    private def emit_multi_assign(targets : Array(Prism::Node),
                                  values : Array(Crystal::ASTNode),
                                  statements : Array(Crystal::ASTNode)) : Nil
      nested = [] of {Prism::MultiTargetNode, Crystal::Var}
      crystal_targets = [] of Crystal::ASTNode
      targets.each do |target|
        if target.is_a?(Prism::MultiTargetNode)
          @@destructure_temp += 1
          temp = Crystal::Var.new("__railcar_destructure#{@@destructure_temp}")
          crystal_targets << temp
          nested << {target.as(Prism::MultiTargetNode), temp}
        else
          crystal_targets << multi_target(target)
        end
      end

      statements << Crystal::MultiAssign.new(crystal_targets, values)

      # Crystal collects a splat target as a Tuple; Ruby collects an Array.
      targets.each do |target|
        if target.is_a?(Prism::SplatNode) &&
           (expr = target.expression).is_a?(Prism::LocalVariableTargetNode)
          name = expr.as(Prism::LocalVariableTargetNode).name
          statements << Crystal::Assign.new(
            Crystal::Var.new(name),
            Crystal::Call.new(Crystal::Var.new(name), "to_a"))
        end
      end

      nested.each do |target, temp|
        inner_targets = [] of Prism::Node
        inner_targets.concat(target.lefts)
        inner_targets << target.rest.not_nil! if target.rest
        inner_targets.concat(target.rights)
        emit_multi_assign(inner_targets, [temp.clone.as(Crystal::ASTNode)], statements)
      end
    end

    # A multi-assignment target is a variable reference, optionally splatted.
    private def multi_target(node : Prism::Node) : Crystal::ASTNode
      case node
      when Prism::SplatNode
        inner = node.expression ? multi_target(node.expression.not_nil!) : Crystal::Var.new("")
        Crystal::Splat.new(inner)
      when Prism::LocalVariableTargetNode    then Crystal::Var.new(node.name)
      when Prism::InstanceVariableTargetNode then Crystal::InstanceVar.new(node.name)
      when Prism::ConstantTargetNode         then Crystal::Path.new(node.name)
      when Prism::MultiTargetNode
        # Nested destructuring has no direct Crystal form; take the inner names.
        node.lefts.first?.try { |inner| multi_target(inner) } || Crystal::Var.new("")
      when Prism::ImplicitRestNode then Crystal::Var.new("")
      else
        translate(node)
      end
    end

    # --- Hash translation ---

    private def translate_hash(elements : Array(Prism::Node)) : Crystal::HashLiteral
      entries = elements.compact_map do |el|
        next nil unless el.is_a?(Prism::AssocNode)
        Crystal::HashLiteral::Entry.new(translate(el.key), translate(el.value_node))
      end
      Crystal::HashLiteral.new(entries)
    end

    # --- Path translation ---

    # Fill in the type argument for includes whose Crystal counterpart is
    # generic (currently Comparable).
    private def resolve_generic_includes(node : Crystal::ASTNode?, class_path : Crystal::Path) : Nil
      return unless node
      case node
      when Crystal::Include
        name_node = node.as(Crystal::Include).name
        if name_node.is_a?(Crystal::Generic)
          generic = name_node.as(Crystal::Generic)
          generic.type_vars = generic.type_vars.map do |argument|
            if argument.is_a?(Crystal::Path) && argument.as(Crystal::Path).names.last == "Self"
              Crystal::Path.new(class_path.names.last).as(Crystal::ASTNode)
            else
              argument
            end
          end
        end
      when Crystal::Expressions
        node.as(Crystal::Expressions).expressions.each { |e| resolve_generic_includes(e, class_path) }
      when Crystal::ModuleDef, Crystal::Def
        # Nested scopes resolve their own includes.
      end
    end

    private def translate_path(klass : Prism::ClassNode) : Crystal::Path
      cp = klass.constant_path
      if cp.is_a?(Prism::ConstantReadNode) || cp.is_a?(Prism::ConstantPathNode)
        constant_path_for(cp)
      else
        Crystal::Path.new(klass.name)
      end
    end

    # --- Parameter translation ---

    # A bare `private` / `protected` / `public` statement, which is a visibility
    # toggle rather than a call.
    private def bare_visibility(node : Prism::Node) : Crystal::Visibility?
      return unless node.is_a?(Prism::CallNode)
      call = node.as(Prism::CallNode)
      return unless call.receiver.nil? && call.arg_nodes.empty? && call.block.nil?
      case call.name
      when "private"   then Crystal::Visibility::Private
      when "protected" then Crystal::Visibility::Protected
      when "public"    then Crystal::Visibility::Public
      end
    end

    # Ruby's `private :foo` / `protected :foo, :bar` sets visibility on methods
    # defined earlier in the same body. Crystal spells that `private def foo`
    # at the definition, and `protected(:foo)` is not a call it accepts -- the
    # parser reads `protected` as a visibility modifier and rejects whatever
    # follows. Recognised here and folded onto the earlier Defs instead.
    private def named_visibility(node : Prism::Node) : {Crystal::Visibility, Array(String)}?
      return unless node.is_a?(Prism::CallNode)
      call = node.as(Prism::CallNode)
      return unless call.receiver.nil? && call.block.nil?
      mode = case call.name
             when "private"   then Crystal::Visibility::Private
             when "protected" then Crystal::Visibility::Protected
             when "public"    then Crystal::Visibility::Public
             else                  nil
             end
      return unless mode
      args = call.arg_nodes
      return if args.empty?
      names = [] of String
      args.each do |arg|
        # Only literal symbols can be resolved; a computed method name is Ruby
        # metaprogramming with no static equivalent.
        return unless arg.is_a?(Prism::SymbolNode)
        names << arg.as(Prism::SymbolNode).value
      end
      {mode.not_nil!, names}
    end

    # Crystal's semantic phase reads visibility from a VisibilityModifier
    # wrapper, and so does its printer; setting Def#visibility alone would be
    # accepted by the compiler but the emitted source would drop the keyword.
    private def wrap_visibility(mode : Crystal::Visibility,
                                def_node : Crystal::Def) : Crystal::ASTNode
      def_node.visibility = mode
      Crystal::VisibilityModifier.new(mode, def_node).at(def_node.location)
    end

    private def apply_visibility(translated : Array(Crystal::ASTNode),
                                 mode : Crystal::Visibility, names : Array(String)) : Nil
      translated.each_with_index do |previous, index|
        if previous.is_a?(Crystal::Def) && names.includes?(previous.as(Crystal::Def).name)
          translated[index] = wrap_visibility(mode, previous.as(Crystal::Def))
        end
      end
    end

    # Ruby's `&blk` is an optional block exposed as a value; Crystal's block
    # argument is required and not a value. The common Ruby idiom is a
    # truthiness test (`if block`, `block ? a : b`), which maps exactly onto
    # `block_given?`.
    class BodyBlock < Crystal::Transformer
      def initialize(@name : String)
      end

      def transform(node : Crystal::Var) : Crystal::ASTNode
        return Crystal::Call.new(nil, "block_given?") if node.name == @name
        node
      end

      # `block.nil?` is the other truthiness spelling of `if block`; left as a
      # method call it would become `block_given?.nil?`.
      def transform(node : Crystal::Call) : Crystal::ASTNode
        if node.name == "nil?" && node.args.empty? &&
           (obj = node.obj).is_a?(Crystal::Var) &&
           obj.as(Crystal::Var).name == @name
          return Crystal::Not.new(Crystal::Call.new(nil, "block_given?"))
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

    # Decides whether a Ruby `&blk` parameter is used as a truthiness probe
    # (`if blk`, `blk.nil?`) or as a value (`blk.call`, passing `blk` on).
    # Only the latter needs to capture the block as a Proc in Crystal.
    class BlockValueUse < Crystal::Transformer
      getter? used = false

      def initialize(@name : String)
      end

      def transform(node : Crystal::Var) : Crystal::ASTNode
        @used = true if node.name == @name
        node
      end

      def transform(node : Crystal::If) : Crystal::ASTNode
        node.cond = scan_condition(node.cond)
        node.then = node.then.transform(self)
        node.else = node.else.transform(self)
        node
      end

      def transform(node : Crystal::Unless) : Crystal::ASTNode
        node.cond = scan_condition(node.cond)
        node.then = node.then.transform(self)
        node.else = node.else.transform(self)
        node
      end

      def transform(node : Crystal::While) : Crystal::ASTNode
        node.cond = scan_condition(node.cond)
        node.body = node.body.transform(self)
        node
      end

      def transform(node : Crystal::Until) : Crystal::ASTNode
        node.cond = scan_condition(node.cond)
        node.body = node.body.transform(self)
        node
      end

      def transform(node : Crystal::Not) : Crystal::ASTNode
        node.exp = scan_condition(node.exp)
        node
      end

      def transform(node : Crystal::And) : Crystal::ASTNode
        node.left = scan_condition(node.left)
        node.right = node.right.transform(self)
        node
      end

      def transform(node : Crystal::Or) : Crystal::ASTNode
        node.left = scan_condition(node.left)
        node.right = node.right.transform(self)
        node
      end

      def transform(node : Crystal::Call) : Crystal::ASTNode
        if node.name == "nil?" && node.args.empty? &&
           (obj = node.obj).is_a?(Crystal::Var) &&
           obj.as(Crystal::Var).name == @name
          return node
        end
        if (obj = node.obj).is_a?(Crystal::Var) && obj.as(Crystal::Var).name == @name
          @used = true
        else
          node.obj = node.obj.try(&.transform(self))
        end
        node.args = node.args.map { |a| a.transform(self).as(Crystal::ASTNode) }
        node.named_args = node.named_args.try(&.map { |na|
          Crystal::NamedArgument.new(na.name, na.value.transform(self)).as(Crystal::NamedArgument)
        })
        node.block = node.block.try(&.transform(self).as(Crystal::Block))
        node.block_arg = node.block_arg.try(&.transform(self))
        node
      end

      private def scan_condition(node : Crystal::ASTNode) : Crystal::ASTNode
        case node
        when Crystal::Var
          node
        when Crystal::Not
          node.exp = scan_condition(node.exp)
          node
        when Crystal::And
          node.left = scan_condition(node.left)
          node.right = scan_condition(node.right)
          node
        when Crystal::Or
          node.left = scan_condition(node.left)
          node.right = scan_condition(node.right)
          node
        when Crystal::Call
          if node.name == "nil?" && node.args.empty? &&
             (obj = node.obj).is_a?(Crystal::Var) &&
             obj.as(Crystal::Var).name == @name
            node
          else
            node.transform(self)
          end
        else
          node.transform(self)
        end
      end
    end

    # Build a Crystal parameter list from a Prism ParametersNode.
    #
    # Ruby and Crystal agree on required/optional/rest/keyword parameters, but
    # Crystal separates keyword arguments from positional ones with a splat, so
    # an anonymous `*` is inserted when keywords exist without a rest parameter.
    #
    # This previously used DefNode#locals, which silently turned every local
    # variable in the method body into a parameter.
    private def build_def_args(parameters : Prism::Node?)
      args = [] of Crystal::Arg
      prelude = [] of Crystal::ASTNode
      splat_index : Int32? = nil
      rest_name : String? = nil
      double_splat : Crystal::Arg? = nil
      block_arg : Crystal::Arg? = nil
      block_parameter : String? = nil

      case parameters
      when Prism::ParametersNode
        parameters.requireds.each { |p| args << Crystal::Arg.new(parameter_name(p)) }

        parameters.optionals.each do |p|
          default = p.as(Prism::OptionalParameterNode).default_value
          args << Crystal::Arg.new(parameter_name(p), default_value: translate(default))
        end

        if rest = parameters.rest
          splat_index = args.size
          # Ruby's anonymous `*` accepts any positional arguments and discards
          # them (`def m(*)`); Crystal's bare `*` is the keyword separator and
          # accepts *none*, so the two are not the same thing. An unnamed splat
          # therefore needs a name to keep the arity, and one that cannot
          # collide with a body local that means something.
          name = parameter_name(rest)
          rest_name = name.empty? ? "_rest" : name
          # Keep the splat parameter as Crystal's Tuple under a private name,
          # and expose Ruby's Array under the source name as a local. A bare
          # `super` forwards the method's Crystal parameters, so overwriting
          # the parameter with an Array used to make `super` try to splat an
          # Array (Crystal only splats Tuples). The untouched Tuple parameter
          # also lets `super` forward the original positional arguments and the
          # named parameters automatically.
          args << Crystal::Arg.new("__railcar_rest__")
        end

        # Crystal's splat parameter is a Tuple and parameters written after
        # `*rest` are keyword parameters there, while Ruby's are trailing
        # positional ones. Keep one rest parameter, turn it into an Array (as
        # Ruby presents it), and peel the post parameters off its end.
        posts = parameters.posts
        if rest_name
          prelude << Crystal::Assign.new(
            Crystal::Var.new(rest_name),
            Crystal::Call.new(Crystal::Var.new("__railcar_rest__"), "to_a"))
        end
        unless posts.empty?
          if name = rest_name
            rest_ref = Crystal::Var.new(name)
            condition = Crystal::Call.new(
              Crystal::Call.new(rest_ref.clone, "size"), "<", [
              Crystal::NumberLiteral.new(posts.size.to_s).as(Crystal::ASTNode),
            ])
            raise_call = Crystal::Call.new(nil, "raise", [
              Crystal::Call.new(Crystal::Path.new("ArgumentError"), "new", [
                Crystal::StringLiteral.new("wrong number of arguments").as(Crystal::ASTNode),
              ]).as(Crystal::ASTNode),
            ])
            prelude << Crystal::If.new(
              condition,
              raise_call,
              nil)
            posts.reverse_each do |post|
              post_name = parameter_name(post)
              next if post_name.empty?
              prelude << Crystal::Assign.new(
                Crystal::Var.new(post_name),
                Crystal::Call.new(Crystal::Var.new(name), "pop"))
            end
          end
        end

        # Crystal requires named parameters to follow a bare `*`. It is only
        # needed for named params: `def f(*, **opts)` is invalid, and `**opts`
        # on its own needs no separator.
        unless parameters.keywords.empty?
          if splat_index.nil?
            splat_index = args.size
            args << Crystal::Arg.new("")
          end
        end

        parameters.keywords.each do |p|
          case p
          when Prism::OptionalKeywordParameterNode
            args << Crystal::Arg.new(p.name, default_value: translate(p.default_value))
          when Prism::RequiredKeywordParameterNode
            args << Crystal::Arg.new(p.name)
          else
            args << Crystal::Arg.new(parameter_name(p))
          end
        end

        if kr = parameters.keyword_rest
          # Same reason as the anonymous positional splat: `def m(**)` has no
          # valid Crystal spelling, but `**opts` accepts and ignores them.
          name = parameter_name(kr)
          keyword_name = name.empty? ? "_keywords" : name
          double_splat = Crystal::Arg.new(keyword_name)
          # Crystal collects keyword arguments into a NamedTuple; Ruby yields
          # a Hash, so convert at the top of the body to keep Hash operations
          # (sort, each_pair, mutation, ...) and inspect output Ruby-shaped.
          prelude << Crystal::Assign.new(
            Crystal::Var.new(keyword_name),
            Crystal::Call.new(Crystal::Var.new(keyword_name), "to_h"))
        end

        # Ruby's &blk is optional and Crystal's declared block argument is
        # required, so it is not emitted. References to the variable become
        # `block_given?` instead -- see rewrite_block_parameter.
        if parameters.block
          block_parameter = parameter_name(parameters.block.not_nil!)
        end
      end

      {args: args, prelude: prelude, splat_index: splat_index,
       double_splat: double_splat, block_arg: block_arg,
       block_parameter: block_parameter}
    end

    private def parameter_name(node : Prism::Node) : String
      case node
      when Prism::RequiredParameterNode        then node.name
      when Prism::OptionalParameterNode        then node.name
      when Prism::RestParameterNode            then node.name
      when Prism::RequiredKeywordParameterNode then node.name
      when Prism::OptionalKeywordParameterNode then node.name
      when Prism::KeywordRestParameterNode     then node.name
      when Prism::BlockParameterNode           then node.name
      else
        ""
      end
    end

    # Block parameters, with Ruby's destructuring lowered.
    #
    # `|acc, (k, v)|` cannot be reconstructed from Crystal's AST: a destructured
    # block parameter is a Var with an empty name. So the pair gets a real name
    # and the body destructures it:
    #
    #   |acc, (k, v)|  ->  |acc, __pair1|
    #                      k = __pair1[0]; v = __pair1[1]
    private def build_block_parameters(parameters : Prism::Node?)
      args = [] of Crystal::Var
      prelude = [] of Crystal::ASTNode
      return {args, prelude} unless parameters.is_a?(Prism::BlockParametersNode)

      inner = parameters.as(Prism::BlockParametersNode).parameters
      return {args, prelude} unless inner.is_a?(Prism::ParametersNode)

      params = inner.as(Prism::ParametersNode)
      params.requireds.each { |p| add_block_parameter(p, args, prelude) }
      params.optionals.each { |p| add_block_parameter(p, args, prelude) }
      params.posts.each { |p| add_block_parameter(p, args, prelude) }
      {args, prelude}
    end

    private def add_block_parameter(node : Prism::Node, args : Array(Crystal::Var),
                                    prelude : Array(Crystal::ASTNode)) : Nil
      case node
      when Prism::RequiredParameterNode
        args << Crystal::Var.new(node.name)
      when Prism::MultiTargetNode
        @@block_temp += 1
        temp = Crystal::Var.new("__pair#{@@block_temp}")
        args << temp
        node.as(Prism::MultiTargetNode).lefts.each_with_index do |left, index|
          next unless left.is_a?(Prism::RequiredParameterNode)
          element = Crystal::Call.new(temp.clone, "[]", [
            Crystal::NumberLiteral.new(index.to_s).as(Crystal::ASTNode),
          ])
          prelude << Crystal::Assign.new(
            Crystal::Var.new(left.as(Prism::RequiredParameterNode).name), element).as(Crystal::ASTNode)
        end
      end
    end
  end
end
