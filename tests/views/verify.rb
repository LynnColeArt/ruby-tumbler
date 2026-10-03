# frozen_string_literal: true
require_relative '../../compiler/tumbler'
require 'weakref'
require 'objspace'

root = File.expand_path('../..', __dir__)
output = File.expand_path(ARGV.fetch(0), root)
FileUtils.mkdir_p(output)
source = File.join(output, 'input.rb')
text = %w[experiments/byte_views.rb tests/views/fixtures.rb].map { |path| File.read(File.join(root, path)) }.join("\n")
# Exercise both sides of the window-analysis bound with shallow source nesting.
[64, 65].each do |count|
  statements = Array.new(count, 'window = source.byteslice(0, 1)').join("\n")
  text += "\ndef view_bound_#{count}(source); #{statements}; window.bytesize; end\n"
end
# The statement bound is independent: use nested slices to reach 64 windows.
[64, 65].each do |count|
  expression = 'source'
  count.times { expression = "#{expression}.byteslice(0, 1)" }
  text += "\ndef view_nested_bound_#{count}(source); #{expression}.bytesize; end\n"
end
File.write(source, text)
Tumbler::Build.new.compile(source, output)
require File.join(output, 'tumbler_native.so')
original = Object.new.extend(Module.new { module_eval(text, source) })
checks = []
assert = lambda do |condition, name|
  raise "FAIL: #{name}" unless condition
  checks << { name: name, passed: true }
end
normalize = lambda do |value|
  case value
  when String then [value.class, value.bytes, value.encoding.name, value.frozen?, value.valid_encoding?, value.ascii_only?]
  when Array then value.map { |child| normalize.call(child) }
  else value
  end
end
outcome = lambda do |receiver, name, *args|
  normalize.call(receiver.public_send(name, *args))
rescue NoMethodError => error
  [:error, error.class, error.name, error.args]
rescue StandardError => error
  [:error, error.class, error.message]
end
compare = lambda do |name, *args|
  assert.call(outcome.call(original, name, *args) == outcome.call(TumblerNative, name, *args), "#{name}/#{args.inspect}")
end
strings = ['', 'abc', 'é世界', "a\0b\xff".b, 'abc'.encode('UTF-16LE'), 'abc'.encode('ISO-2022-JP')]
positions = [-2**100, -20, -3, -1, 0, 1, 3, 20, 2**100, nil, 1.5]
counts = [-2**100, -1, 0, 1, 2, 64, 2**100, nil, 1.5]
strings.each do |string|
  positions.product(counts).each do |offset, count|
    %i[window_length window_sum window_copy window_alias window_nested_length window_repeated_sum
       view_rebind view_equal_distinct view_dead view_nested_output view_array_nil].each { |name| compare.call(name, string, offset, count) }
  end
end
random = Random.new(20261003)
200.times do
  input = random.bytes(random.rand(0..100)).force_encoding(%w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE Shift_JIS ISO-2022-JP].sample(random: random))
  offset, count = random.rand(-120..120), random.rand(-2..150)
  %i[window_copy window_sum window_alias view_nested_output].each { |name| compare.call(name, input, offset, count) }
  compare.call(:view_byte, input, offset, count, random.rand(-120..120))
end
[Class.new(String).new('abc'), nil, false, 42].each do |input|
  %i[window_length window_sum window_copy].each { |name| compare.call(name, input, 0, 2) }
end
singleton = +'abc'
singleton.define_singleton_method(:byteslice) { |offset, count| 'changed' }
compare.call(:window_length, singleton, 0, 1)
%w[view_nested_bound_64 view_nested_bound_65 view_bound_64 view_bound_65].each { |name| compare.call(name, 'abc') }
[-2**100, -2**62, -1, 0, 1, 2**62 - 1, 2**100, nil].each { |n| compare.call(:view_dead_arithmetic, 'abc', 0, 3, n) }
[-5, -3, -1, 0, 2, 3, 20, 2**100, nil].each { |n| compare.call(:view_byte, 'abc', 0, 3, n) }
[0, 1, 2, 65_536, 65_537].each { |n| compare.call(:window_sum, 'a' * n, 0, n) }
compare.call(:view_bad_loop, 'abc', 0, 3)
compare.call(:view_short_loop, 'abc', 0, 3)

# Unknown conversion must retain order, run once, and preserve captured receiver.
factory = lambda do
  input, log = +'before', []
  offset = Object.new
  offset.define_singleton_method(:to_int) { log << :offset; input.replace('after'); GC.start; GC.compact; 0 }
  count = Object.new
  count.define_singleton_method(:to_int) { log << :count; 3 }
  [input, offset, count, log]
end
expected, actual = factory.call, factory.call
assert.call(outcome.call(original, :window_alias, *expected.take(3)) == outcome.call(TumblerNative, :window_alias, *actual.take(3)) &&
            expected[3] == actual[3] && actual[3] == [:offset, :count], 'coercion order, mutation and GC before bounds fallback')
[original, TumblerNative].each { |receiver| receiver.define_singleton_method(:mutate_source) { |s| s.replace('changed later'); GC.start; GC.compact } }
expected, actual = +'before', +'before'
assert.call(outcome.call(original, :view_after_callback, expected, 0, 3) == outcome.call(TumblerNative, :view_after_callback, actual, 0, 3), 'snapshot survives later callback mutation')

alias_result = TumblerNative.window_alias(+'abc', 0, 2)
assert.call(alias_result[0].equal?(alias_result[1]), 'aliases materialize once')
distinct = TumblerNative.view_equal_distinct('abc', 0, 2)
assert.call(!distinct[0].equal?(distinct[1]), 'equal independent slices keep distinct identity')
distinct[0].replace('changed')
assert.call(distinct[1] == 'ab', 'materialized slices mutate independently')
allocations = lambda do |name, arguments|
  operation = TumblerNative.method(name)
  10.times { operation.call(*arguments) }
  GC.start
  GC.disable
  before = GC.stat(:total_allocated_objects)
  100.times { operation.call(*arguments) }
  GC.stat(:total_allocated_objects) - before
ensure
  GC.enable
end
assert.call(allocations.call(:window_length, ['abc', 0, 2]) <= 2, 'length allocates no Ruby objects')
assert.call(allocations.call(:window_sum, ['abc', 0, 2]) <= 2, 'scan allocates no Ruby objects')
assert.call(allocations.call(:window_repeated_sum, ['abc', 0, 2]) <= 2, 'shared scans allocate no Ruby objects')
assert.call(allocations.call(:window_alias, ['abc', 0, 2]) <= 202, 'escaping alias creates one String and one Array')

old_compact = GC.auto_compact
begin
  GC.auto_compact = true
  GC.stress = true
  3.times do
    %i[window_copy window_alias view_nested_output window_sum].each { |name| compare.call(name, +'é世界', 1, 3) }
  end
ensure
  GC.stress = false
  GC.auto_compact = old_compact
end
GC.verify_compaction_references(double_heap: true, toward: :empty)
assert.call(allocations.call(:window_sum, ['abc', 0, 2]) <= 2, 'view fast path remains active after compaction')

# Leave the frame before GC, so its source pointer cannot act as a stale stack root.
def retained_slice
  input = 'x' * (8 * 1024 * 1024)
  [WeakRef.new(input), TumblerNative.window_copy(input, 0, 1)]
end
reference, result = retained_slice
5.times { GC.start; GC.compact }
assert.call(!reference.weakref_alive? && result == 'x', 'tiny escaping copy releases 8 MiB backing source')
retention = { input_bytes: 8 * 1024 * 1024, source_alive_after_gc: !!reference.weakref_alive?,
              output_storage_bytes: ObjectSpace.memsize_of(result) }

manifest = JSON.parse(File.read(File.join(output, 'manifest.json')))
plans = manifest.fetch('byte_view_paths').to_h { |plan| [plan['name'], plan] }
%w[window_sum window_length window_copy window_alias window_repeated_sum view_nested_output view_dead_arithmetic view_nested_bound_64].each do |name|
  assert.call(plans.key?(name), "view plan #{name}")
end
%w[view_after_callback view_bad_loop view_short_loop view_nested_bound_65 view_bound_64 view_bound_65].each do |name|
  assert.call(!plans.key?(name), "generic boundary #{name}")
end
assert.call(plans['window_repeated_sum']['original_scans'] == 2 && plans['window_repeated_sum']['distinct_scans'] == 1, 'two logical loops share one pure scan')
%w[slice slice_private slice_protected size size_private byte byte_private plus plus_private less less_private mutation_loop].each do |probe|
  stdout, stderr, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'guard-probe.rb'), output, probe)
  assert.call(status.success? && stdout.include?('PASS'), "isolated dependency #{probe}: #{stderr}")
end
# Frontend boundaries keep unsupported arities and splats explicit.
['x.byteslice(1)', 'x.byteslice(0, 1, 2)', 'x.getbyte()', 'x.getbyte(0, 1)', 'x.getbyte(0) { 1 }', 'x.byteslice(*x)'].each do |body|
  path = File.join(output, 'unsupported.rb')
  File.write(path, "def bad(x); #{body}; end")
  begin
    Tumbler::Frontend.new(path).compile
    raise "accepted #{body}"
  rescue Tumbler::Unsupported => error
    assert.call(error.message.include?(path), "diagnostic #{body}")
  end
end
controls = []
{ 'scalar' => { 'TUMBLER_DISABLE_VIEW_VECTORIZE' => '1' },
  'materialized' => { 'TUMBLER_MATERIALIZE_BYTE_VIEWS' => '1' },
  'generic' => { 'TUMBLER_DISABLE_BYTE_VIEWS' => '1' } }.each do |mode, settings|
  directory = "#{output}-#{mode}"
  stdout, stderr, status = Open3.capture3(settings, RbConfig.ruby, File.join(root, 'compiler/tumbler.rb'),
                                        File.join(root, 'experiments/byte_views.rb'), directory)
  raise "control build failed #{mode}: #{stderr}" unless status.success?
  stdout, stderr, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'mode-probe.rb'), directory, mode)
  assert.call(status.success?, "control behavior #{mode}: #{stderr}")
  controls << JSON.parse(stdout)
  ir = File.read(File.join(directory, 'optimized.ll'))
  assert.call(!ir.include?('llvm.vector.reduce.add.v4i32'), 'scalar control omits byte SIMD reduction') if mode == 'scalar'
end
assert.call(File.read(File.join(output, 'optimized.ll')).include?('llvm.vector.reduce.add.v4i32'), 'optimized byte loop has a vector reduction')
File.write(File.join(root, 'benchmarks/results/byte-view-verification.json'), JSON.pretty_generate({
  schema_version: 1, runtime: RUBY_DESCRIPTION, count: checks.length, compiler_manifest: manifest,
  retention: retention, controls: controls, control_case_count: controls.sum { |control| control.fetch('count') }, checks: checks
}) + "\n")
puts "PASS: #{checks.length} derived byte-view differential and boundary checks"
