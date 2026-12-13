# Renders translation notes into the generated Crystal as comments.
#
# The transpiler never refuses to produce output. Instead every construct it
# could not translate faithfully gets a TODO comment placed immediately above
# the code emitted in its place, so the output stays compilable and every
# approximation is visible at the exact line it affects.
#
# Placement works by anchoring: each noted Crystal node is rendered with
# #to_s, and the first occurrence of that text at or after a moving cursor is
# where the comment goes. Walking the AST in preorder means anchors are matched
# in emitted order, so repeated identical statements each get their own marker.
#
# A construct that renders to nothing (a dropped clause) cannot be anchored
# inline; it still appears in the file header summary, so nothing is lost.

require "compiler/crystal/syntax"
require "./translation_notes"

module Railcar
  module Comments
    # Collects noted nodes in preorder. Uses before_transform because the base
    # Transformer covers every node type; overriding #transform would only see
    # the types we define.
    class Collector < Crystal::Transformer
      getter found = [] of {Crystal::ASTNode, Array(Notes::Note)}

      def before_transform(node)
        if node.is_a?(Crystal::ASTNode)
          notes = Notes.notes_for(node)
          found << {node, notes} unless notes.empty?
        end
      end
    end

    def self.emit(ast : Crystal::ASTNode) : String
      return ast.to_s if Notes.empty?

      collector = Collector.new
      collector.transform(ast)

      # Render after collection: transform rebuilds containers in place, so the
      # text must come from the final tree.
      body = ast.to_s

      insertions = [] of {Int32, String}
      cursor = 0

      collector.found.each do |node, notes|
        snippet = begin
          node.to_s
        rescue
          ""
        end
        next if snippet.strip.empty?

        idx = body.index(snippet, cursor)
        next unless idx

        line_start = body.rindex('\n', idx)
        line_start = line_start ? line_start + 1 : 0
        indent = body[line_start...idx] || ""
        indent = "" unless indent.matches?(/\A[ \t]*\z/)

        text = notes.map(&.render(indent)).join('\n') + "\n"
        insertions << {line_start, text}
        cursor = idx + snippet.size
      end

      # Apply back to front so earlier offsets stay valid.
      insertions.sort_by { |pos, _| -pos }.each do |pos, text|
        body = body[0, pos] + text + body[pos..]
      end

      header(body)
    end

    # A compact index at the top of the file: every distinct marker with its
    # count and reason. One grep target per file, plus the inline comments.
    private def self.header(body : String) : String
      summary = Notes.summary
      return body if summary.empty?

      total = Notes.all.size
      lines = ["# === railcar: #{total} untranslated construct#{total == 1 ? "" : "s"} ==="]
      summary.each do |marker, _node_type, count, reason|
        lines << "# [#{marker}] x#{count} -- #{reason}"
      end
      lines << "# Each one is marked inline as TODO(railcar ...). Do not delete these"
      lines << "# without fixing the translation: they are the triage list."
      lines.join('\n') + "\n#\n" + body
    end
  end
end
