# frozen_string_literal: true
# Exercise the shared emitter's original kernel entry API without replacing
# historical measured units or changing the existing deferred tests.
require_relative '../compiler/tumbler'
require 'json'
ROOT = File.expand_path('..', __dir__)
relative_output = ENV.fetch('TUMBLER_KERNEL_REGRESSION_OUTPUT', 'build/materialized-continuation/kernel-regression')
output = File.join(ROOT, relative_output)
FileUtils.mkdir_p(output)
source = "# frozen_string_literal: true\n" + File.read(File.join(ROOT, 'experiments/materialization.rb')) +
         "\n" + File.read(File.join(__dir__, 'native/deferred-fixtures.rb'))
path = File.join(output, 'input.rb')
File.write(path, source)
Tumbler::Build.new.compile(path, output)
require File.join(output, 'tumbler_native.so')
original = Object.new.extend(Module.new { module_eval(source, path) })
$checks = []
def assert(condition, description)
  raise description unless condition
  $checks << description
end
require_relative 'native/strings'
tests = File.join(__dir__, 'native/deferred.rb')
isolated = File.read(tests).gsub('build/native-tests', relative_output)
                      .gsub('build/deferred-mutable-tests', "#{relative_output}/mutable")
eval(isolated, TOPLEVEL_BINDING, tests)
verify_deferred(original)
verify_deferred_operators(original)
puts JSON.generate(checks: $checks.length, runtime: RUBY_DESCRIPTION, output: output)
