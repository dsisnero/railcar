# Prism ships as a *default gem* on current Rubies, and a default gem has no
# source tree to `make static` from. Override this to point at a standalone
# prism install:
#   gem install prism --install-dir /tmp/prismgem
#   make PRISM_GEM=/tmp/prismgem/gems/prism-<version>
PRISM_GEM ?= $(shell ruby -e "puts Gem::Specification.find_by_name('prism').gem_dir" 2>/dev/null)
BUILD_DIR := build
LIB_DIR := $(BUILD_DIR)/lib
BLOG_URL := https://ruby2js.github.io/ruby2js/releases/demo-blog.tar.gz

all: $(BUILD_DIR)/railcar $(BUILD_DIR)/railcar-ast

$(LIB_DIR)/libprism.a:
	@if [ -z "$(PRISM_GEM)" ]; then echo "Error: prism gem not found. Install with: gem install prism"; exit 1; fi
	@if [ ! -f "$(PRISM_GEM)/Makefile" ]; then \
	  echo "Error: no prism sources at '$(PRISM_GEM)'."; \
	  echo "Prism is a default gem on this Ruby, so the C library can't be built from it."; \
	  echo "Install a standalone copy and point PRISM_GEM at it:"; \
	  echo "  gem install prism --install-dir /tmp/prismgem"; \
	  echo "  make PRISM_GEM=/tmp/prismgem/gems/prism-<version>"; \
	  exit 1; \
	fi
	@mkdir -p $(LIB_DIR)
	cd $(PRISM_GEM) && make static
	cp $(PRISM_GEM)/build/libprism.a $(LIB_DIR)/

$(BUILD_DIR)/demo/blog/Gemfile:
	@mkdir -p $(BUILD_DIR)/demo
	curl -sL $(BLOG_URL) | tar xz -C $(BUILD_DIR)/demo

CRYSTAL_STDLIB := $(shell crystal env CRYSTAL_PATH | tr ':' '\n' | grep -v '^lib$$' | head -1)

lib/llvm: shard.yml
	shards install

$(BUILD_DIR)/railcar: $(LIB_DIR)/libprism.a lib/llvm $(shell find src -name '*.cr' 2>/dev/null)
	CRYSTAL_CONFIG_PATH="lib:$(CRYSTAL_STDLIB)" CRYSTAL_STDLIB="$(CRYSTAL_STDLIB)" crystal build src/cli.cr -o $(BUILD_DIR)/railcar

$(BUILD_DIR)/railcar-ast: $(LIB_DIR)/libprism.a lib/llvm $(shell find src -name '*.cr' 2>/dev/null)
	CRYSTAL_CONFIG_PATH="lib:$(CRYSTAL_STDLIB)" CRYSTAL_STDLIB="$(CRYSTAL_STDLIB)" crystal build src/cli/ast.cr -o $(BUILD_DIR)/railcar-ast

test: $(LIB_DIR)/libprism.a $(BUILD_DIR)/demo/blog/Gemfile
	CRYSTAL_CONFIG_PATH="lib:$(CRYSTAL_STDLIB)" crystal spec

# Conformance: measures how much plain Ruby actually transpiles, compiles,
# and produces the same output as Ruby itself. Ruby is the oracle, so this
# needs no stored expectations beyond the cache in conformance/expected.
conformance: $(BUILD_DIR)/railcar
	ruby tools/conformance.rb

# Regenerate the oracle outputs (run after adding or editing cases).
conformance-update: $(BUILD_DIR)/railcar
	ruby tools/conformance.rb --update

# Real-world Ruby: fetch a pinned corpus of gems and count what the translator
# can't handle yet. corpus/ is gitignored (HexaPDF is AGPL and must not be
# vendored). See tools/corpus.rb for the driver vs census distinction.
corpus: $(BUILD_DIR)/railcar
	ruby tools/corpus.rb

census: $(BUILD_DIR)/railcar
	ruby tools/corpus.rb census

# Per-gem driver status: what each real gem needs next.
report: $(BUILD_DIR)/railcar
	ruby tools/corpus.rb report

# Execute one versioned gem port end to end and diff its driver against Ruby.
GEM ?= terminal-table
verify: $(BUILD_DIR)/railcar
	ruby tools/corpus.rb verify $(GEM)

# Transpile every example gem into a mirrored Crystal project tree with
# `railcar --project` (one .cr per .rb, requires rewritten to relative paths)
# under build/projects/<gem>/. Covers all gems in tools/corpus.rb: the four
# driver gems plus the sequel, solid_cache, hexapdf, rouge and ruby-lsp census
# gems.
projects: $(BUILD_DIR)/railcar
	ruby tools/corpus.rb projects

# Formatting and static checks.
format:
	crystal tool format src spec

lint:
	ameba src spec

clean:
	rm -rf $(BUILD_DIR)
	rm -rf temp/*

.PHONY: all test conformance conformance-update corpus census report projects verify format lint clean
