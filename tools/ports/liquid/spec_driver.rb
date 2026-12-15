# Runs Liquid's Minitest suite synchronously under tools/observe.rb so
# parameter/return types come from the gem's own tests.
root = File.expand_path("../../..", __dir__)
gem_root = File.join(root, "corpus", "liquid-git")
$LOAD_PATH.unshift File.join(gem_root, "lib")
$LOAD_PATH.unshift File.join(gem_root, "test")

require "minitest"
# test_helper requires minitest/autorun; suppress its at_exit hook so the suite
# runs while observe.rb's TracePoint is still enabled.
module Minitest
  def self.autorun
  end
end

Dir.chdir(gem_root) do
  require "test_helper"
  Dir.glob("test/{integration,unit}/**/*_test.rb").sort.each do |file|
    require File.expand_path(file)
  end
  code = Minitest.run(["--seed", "1"])
  exit(code)
end
