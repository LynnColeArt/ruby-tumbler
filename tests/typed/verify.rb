# frozen_string_literal: true
require_relative '../../compiler/tumbler'
require 'json'
require 'timeout'
root = File.expand_path('../..', __dir__)
output = File.expand_path(ARGV.fetch(0), root)
FileUtils.mkdir_p(output)
text = %w[experiments/typed_calls.rb tests/typed/fixtures.rb].map { |path| File.read(File.join(root, path)) }.join("\n")
[32, 33].each do |count|
  text += "\ndef typed_calls_#{count}(value); #{Array.new(count, 'typed_step(value)').join('; ')}; end\n"
end
[16, 17].each do |count|
  tuples = %w[1 true nil].repeated_permutation(3).take(count)
  text += "\ndef typed_variants_#{count}(value); #{tuples.map { |args| "typed_signature(#{args.join(', ')})" }.join('; ')}; end\n"
end
# Eight active method frames including the root are allowed; nine are generic.
[8, 9].each do |depth|
  (depth - 1).downto(0) do |index|
    body = index == depth - 1 ? 'value + 1' : "typed_depth_#{depth}_#{index + 1}(value)"
    text += "\ndef typed_depth_#{depth}_#{index}(value); #{body}; end\n"
  end
end
[512, 513].each do |nodes|
  # Root sequence + call + read + six callee nodes = nine nodes.
  text += "\ndef typed_nodes_#{nodes}(value); typed_step(value); #{Array.new(nodes - 9, '1').join('; ')}; end\n"
end
# A shallow acyclic DAG can expand to many dynamic calls without any loop.
8.downto(0) do |index|
  body = index == 8 ? 'value + 1' : Array.new(4, "typed_fanout_#{index + 1}(value)").join('; ')
  text += "\ndef typed_fanout_#{index}(value); #{body}; end\n"
end
source = File.join(output, 'input.rb')
File.write(source, text)
Tumbler::Build.new.compile(source, output)
require File.join(output, 'tumbler_native.so')
original = Object.new.extend(Module.new { module_eval(text) })
checks = []
assert = lambda do |condition, name|
  raise "FAIL: #{name}" unless condition
  checks << { name: name, passed: true }
end
outcome = lambda do |receiver, name, *args|
  receiver.public_send(name, *args)
rescue NoMethodError => error
  [error.class, error.name, error.args]
rescue StandardError => error
  [error.class, error.message]
end
compare = lambda do |name, *args|
  assert.call(outcome.call(original, name, *args) == outcome.call(TumblerNative, name, *args), "#{name}/#{args.inspect}")
end
names = %i[typed_chain typed_branch typed_boolean typed_nil typed_polymorphic typed_argument_order typed_false typed_zero typed_absent typed_dead_argument typed_in_branch typed_deep typed_branch_outer]
values = [-2**100, -2**62, -2**61, -1, 0, 1, 255, 2**61, 2**62 - 1, 2**100, nil, false, 1.5, '3']
values.each { |value| names.each { |name| compare.call(name, value) } }
random = Random.new(20261003)
400.times { value = random.rand(-1_000_000..1_000_000); names.each { |name| compare.call(name, value) } }
[-1, 0, 1, 31, 511, 512, 1022, 1023, 1024, 1025].each do |count|
  compare.call(:typed_shared_budget, count)
  [-1, 0, 7, 255].each { |seed| compare.call(:typed_fold, seed, count) }
end
%w[typed_calls_32 typed_calls_33 typed_variants_16 typed_variants_17 typed_depth_8_0 typed_depth_9_0 typed_nodes_512 typed_nodes_513 typed_union typed_recursive typed_arity].each { |name| compare.call(name, 3) }
[original, TumblerNative].each { |receiver| receiver.define_singleton_method(:outside_unit) { |value| value + 99 } }
compare.call(:typed_unknown, 3)
compare.call(:typed_no_args)
compare.call(:typed_fanout_1, 1)
# Exhaustion must enter the generic interruptible loop, including via calls.
worker = Thread.new { TumblerNative.typed_fold(7, 1_000_000_000) }
worker.report_on_exception = false
sleep 0.02
worker.raise(Interrupt, 'typed cancellation')
begin
  Timeout.timeout(2) { worker.value }
  raise 'long loop did not cancel'
rescue Interrupt
  assert.call(true, 'long typed loop falls back and remains cancellable')
ensure
  worker.kill if worker.alive?
end
# Non-owner receivers retain their own lookup and actual self.
copy = TumblerNative.dup
copy.define_singleton_method(:typed_step) { |value| value + 100 }
expected = Object.new.extend(Module.new { module_eval(text) })
expected.define_singleton_method(:typed_step) { |value| value + 100 }
assert.call(expected.typed_chain(3) == copy.typed_chain(3), 'copied receiver retains its lookup')
GC.stress = true
5.times { compare.call(:typed_chain, 2**100); compare.call(:typed_branch, -2**62) }
GC.stress = false
GC.verify_compaction_references(double_heap: true, toward: :empty)
compare.call(:typed_chain, 7)
manifest = JSON.parse(File.read(File.join(output, 'manifest.json')))
plans = manifest.fetch('typed_call_paths').to_h { |plan| [plan['name'], plan] }
%w[typed_chain typed_branch typed_fold typed_polymorphic typed_nil typed_boolean typed_in_branch typed_calls_32 typed_variants_16 typed_depth_8_0 typed_nodes_512 typed_deep typed_branch_outer typed_no_args typed_fanout_1].each { |name| assert.call(plans.key?(name), "specialization #{name}") }
%w[typed_recursive typed_unknown typed_union typed_arity typed_calls_33 typed_variants_17 typed_depth_9_0 typed_nodes_513].each { |name| assert.call(!plans.key?(name), "generic boundary #{name}") }
assert.call(plans['typed_polymorphic']['variants'].map { |variant| variant['parameter_types'] }.sort == [%w[boolean], %w[integer], %w[nil]], 'one callee specialized for three inferred signatures')
assert.call(plans['typed_fanout_1']['shared_work_budget'] == 2048 && plans['typed_fanout_1']['budget_charges'] == %w[loop_condition call], 'one budget charges calls and loop checks')
assert.call(plans['typed_nodes_512']['analysis_nodes'] == 512, 'node bound counts the complete analyzed graph')
assert.call(plans['typed_chain']['variants'].length == 1 && plans['typed_chain']['calls'].length == 2, 'same signature reuses one variant')
assert.call(plans['typed_branch']['variants'].any? { |variant| variant['parameter_types'] == %w[boolean integer] }, 'boolean result stays typed into callee')
allocations = lambda do
  operation, args = TumblerNative.method(:typed_fold), [7, 32]
  10.times { operation.call(*args) }
  GC.start
  before = GC.stat(:total_allocated_objects)
  100.times { operation.call(*args) }
  GC.stat(:total_allocated_objects) - before
end
assert.call(allocations.call <= 2, 'typed scalar kernel allocates no Ruby objects')
ir = File.read(File.join(output, 'methods.ll'))
typed_definitions = ir.scan(/define (?:hidden|internal) i32 @tumbler_typed_.*?^}/m).join("\n")
assert.call(!typed_definitions.include?('@tumbler_immediate') && !typed_definitions.include?('@tumbler_call('), 'typed ABI has neither boxing nor Ruby dispatch')
assert.call(typed_definitions.include?('ptr %budget)'), 'callee receives shared budget')
# Exercise the raw typed ABI with exact work budgets. The C probe links the
# generated IR directly; pure scalar execution needs no Ruby VM initialization.
fanout_index = manifest.fetch('methods').index('typed_fanout_1')
probe_source = File.join(output, 'budget-probe.c')
File.write(probe_source, <<~C)
  extern int tumbler_typed_#{fanout_index}_root(long *, long *, long *);
  int main(void) {
    long input[] = {1}, result = 0, budget = 2048;
    if (tumbler_typed_#{fanout_index}_root(input, &result, &budget) || budget != 0) return 1;
    budget = 21844; /* 4 + 16 + ... + 16384 calls, including the final leaf. */
    if (!tumbler_typed_#{fanout_index}_root(input, &result, &budget) || result != 2 || budget != 0) return 2;
    budget = 21843;
    if (tumbler_typed_#{fanout_index}_root(input, &result, &budget) || budget != 0) return 3;
    return 0;
  }
C
probe_path = File.join(output, 'budget-probe')
builder = Tumbler::Build.new
builder.command('clang', '-O3', '-fuse-ld=lld', probe_source, File.join(output, 'optimized.ll'),
                '-L' + RbConfig::CONFIG.fetch('libdir'), '-lruby', '-o', probe_path)
stdout, stderr, status = Open3.capture3(probe_path)
assert.call(status.success?, "native work-budget boundary/fanout probe: #{stderr}")
probes = %w[replace transitive private protected remove undef prepend hook plus less plus_private plus_protected between_calls]
probes.each do |probe|
  stdout, stderr, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'guard-probe.rb'), output, probe)
  assert.call(status.success? && JSON.parse(stdout)['passed'], "lookup/effect probe #{probe}: #{stderr}")
end
# A mismatched runtime identity must disable direct calls, retaining dispatch.
mismatch = output + '-mismatch'
stdout, stderr, status = Open3.capture3({ 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST' => '00' * 20 }, RbConfig.ruby,
  File.join(root, 'compiler/tumbler.rb'), source, mismatch)
raise stderr unless status.success?
stdout, stderr, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'guard-probe.rb'), mismatch, 'replace')
assert.call(status.success? && JSON.parse(stdout)['passed'], "mismatched runtime fallback: #{stderr}")
File.write(File.join(root, 'benchmarks/results/typed-call-verification.json'), JSON.pretty_generate({ count: checks.length,
  runtime: RUBY_DESCRIPTION, compiler_manifest: manifest, checks: checks }) + "\n")
puts "PASS: #{checks.length} typed-call differential and boundary checks"
