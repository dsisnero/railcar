# Runs terminal-table's own RSpec suite under tools/observe.rb so parameter
# and return types come from the gem's tests rather than one driver path.
root = File.expand_path("../../..", __dir__)
$LOAD_PATH.unshift File.join(root, "corpus", "terminal-table-git", "lib")
$LOAD_PATH.unshift File.join(root, "corpus", "terminal-table-git", "spec")
require "rspec/core"
Dir.chdir(File.join(root, "corpus", "terminal-table-git")) do
  exit RSpec::Core::Runner.run(["spec"], err = $stderr, out = $stdout)
end
