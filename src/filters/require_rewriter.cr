# Filter: rewrite `require` targets to point at the project's own files.
#
# Crystal resolves `require "foo"` against library paths, so a Ruby gem's
# `require "terminal-table/cell"` would look for an installed shard instead of
# the sibling file just emitted. Relative requires are what make a transpiled
# tree behave like a normal Crystal project:
#
#   require "terminal-table/cell"   ->   require "./cell"
#
# Targets with no matching file in the tree (stdlib, third-party gems) are left
# alone, so `require "json"` still means Crystal's JSON.

require "compiler/crystal/syntax"

module Railcar
  class RequireRewriter < Crystal::Transformer
    # files: "terminal-table/cell" => "terminal-table/cell" (relative to output root)
    # current: path of the file being emitted, relative to the output root
    def initialize(@files : Hash(String, String), @current : String)
      # File.dirname("builder") is ".", which would count as one directory to
      # walk up out of. The root is the absence of a directory, not ".".
      dir = File.dirname(@current)
      @from = dir == "." ? "" : dir
    end

    def transform(node : Crystal::Require) : Crystal::ASTNode
      target = node.string
      resolved = resolve(target)
      return node unless resolved

      rewritten = Crystal::Require.new(relative(resolved))
      rewritten.location = node.location
      rewritten
    end

    private def resolve(target : String) : String?
      cleaned = target.sub(/^\.\//, "")
      return @files[cleaned]? if @files.has_key?(cleaned)

      # Gems are inconsistent about underscores versus the file they name
      # (`builder/xmlmarkup` lives in xml_markup.rb), so compare without them.
      key = cleaned.downcase.delete("_-")
      @files.each do |name, path|
        return path if name.downcase.delete("_-") == key
      end
      nil
    end

    # Both paths are relative to the output root, so walk up out of the current
    # directory and back down into the target.
    private def relative(target : String) : String
      from = @from.empty? ? [] of String : @from.split('/')
      to = target.split('/')

      common = 0
      while common < from.size && common < to.size && from[common] == to[common]
        common += 1
      end

      ups = from.size - common
      parts = [] of String
      ups.times { parts << ".." }
      parts.concat(to[common..])

      "./" + parts.join('/')
    end
  end
end
