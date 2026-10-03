# frozen_string_literal: true

require_relative '../../compiler/tumbler'
root = File.expand_path('../..', __dir__)
output = File.expand_path(ARGV.fetch(0, 'build/call-tests'), root)
FileUtils.mkdir_p(output)
source = File.join(output, 'input.rb')
boundaries = []
[16, 17].each do |count|
  # Count includes the final query call.
  body = Array.new(count - 1, 'call_leaf(value)').join("\n") + "\ncall_leaf(value).bytesize"
  boundaries << "def call_count_#{count}(value); #{body}; end"
end
(0..8).each do |depth|
  expression = depth.zero? ? 'call_leaf(value).bytesize' : "call_depth_#{depth - 1}(value)"
  boundaries << "def call_depth_#{depth}(value); #{expression}; end"
end
[64, 65].each do |count|
  # One nested aggregate expression exercises the object-analysis bound.
  expression = 'call_leaf(value).bytesize'
  count.times { expression = "[#{expression}]" }
  boundaries << "def call_objects_#{count}(value); #{expression}; end"
end
parts = %w[experiments/request_kernels.rb experiments/request_calls.rb tests/calls/fixtures.rb]
File.write(source, parts.map { |path| File.read(File.join(root, path)) }.join("\n") + "\n" + boundaries.join("\n"))
Tumbler::Build.new.compile(source, output)
require File.join(output, 'tumbler_native.so')
original = Object.new.extend(Module.new { module_eval(File.read(source), source) })
checks = []
assert = lambda do |condition, name|
  raise "FAIL: #{name}" unless condition
  checks << { name: name, passed: true }
end
normalize = lambda do |value|
  case value
  when String then [:string, value.bytes, value.encoding.name, value.frozen?, value.class]
  when Array then value.map { |child| normalize.call(child) }
  when Hash then [:hash, value.map { |key, child| [normalize.call(key), normalize.call(child)] }]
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
  assert.call(outcome.call(original, name, *args) == outcome.call(TumblerNative, name, *args), "#{name}: #{args.inspect}")
end

values = ['', 'a', 'é', '世界', "a\0b", 'x' * 4096, nil, false, 42]
values.product(values).each do |a, b|
  %i[response_get response_head response_rack_get response_rack_head fusion_length call_alias call_borrowed call_dead call_graph call_dynamic_hash].each { |name| compare.call(name, a, b) }
end
values.each do |value|
  %i[call_nested call_frozen call_bad_arity].each { |name| compare.call(name, value) }
  [nil, false, true, 0, '', Object.new].each { |condition| compare.call(:call_branch, value, condition) }
  [-2**100, -2**62, -1, 0, 1, 2**62 - 1, 2**100, nil, 1.5].each { |number| compare.call(:call_overflow, value, number) }
end
[0, 1, 3, 10].each { |value| compare.call(:call_recursive, value) }
random = Random.new(20261003)
encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE Shift_JIS ISO-8859-1 ISO-2022-JP]
200.times do
  a, b = 2.times.map { random.bytes(random.rand(0..30)).force_encoding(encodings.sample(random: random)) }
  %i[response_get response_head response_rack_get response_rack_head call_alias call_dead call_graph call_dynamic_hash].each { |name| compare.call(name, a, b) }
end
[-2**100, -2**62, -1, 0, 2**62 - 1, 2**100, nil].each do |number|
  %i[call_dead_argument call_dead_array call_dead_conversion].each { |name| compare.call(name, 'value', number) }
end
%w[call_count_16 call_count_17 call_depth_5 call_depth_6 call_depth_7 call_depth_8 call_objects_64 call_objects_65].each do |name|
  compare.call(name, 'value')
end
dag = TumblerNative.call_array_dag('value')
assert.call(dag[0].equal?(dag[1]) && dag[0][0].equal?(dag[0][1]), 'large aggregate DAG preserves aliases without exponential analysis')
%w[bare_call binding frame_name array_splat hash_splat excessive_array excessive_hash excessive_arguments].each do |name|
  body = { 'bare_call' => 'missing', 'binding' => 'binding()', 'frame_name' => '__method__()',
           'array_splat' => '[*x]', 'hash_splat' => '{**x}', 'excessive_array' => "[#{(['x'] * 17).join(',')} ]",
           'excessive_hash' => "{#{(0...17).map { |i| "#{i} => x" }.join(',')}}",
           'excessive_arguments' => "missing(#{(['x'] * 17).join(',')})" }.fetch(name)
  path = File.join(output, 'unsupported.rb')
  File.write(path, "def unsupported(x); #{body}; end")
  begin
    Tumbler::Frontend.new(path).compile
    raise "accepted #{name}"
  rescue Tumbler::Unsupported => error
    assert.call(error.message.include?(path), "diagnostic for #{name}")
  end
end
%i[call_empty_array call_nested_array].each do |name|
  name == :call_empty_array ? compare.call(name) : compare.call(name, 'value')
end
assert.call(TumblerNative.call_self.equal?(TumblerNative) && original.call_self.equal?(original), 'self is the actual entry receiver')
original.define_singleton_method(:record_arguments) { |*args| args }
TumblerNative.define_singleton_method(:record_arguments) { |*args| args }
compare.call(:call_arguments, 'before')
assert.call(TumblerNative.call_arguments('before') == ['before', 1, 1], 'call arguments snapshot local values left to right')
original.define_singleton_method(:failing_hook) { |value| raise "failed #{value}" }
TumblerNative.define_singleton_method(:failing_hook) { |value| GC.start; GC.compact; raise "failed #{value}" }
10.times { compare.call(:call_exception, +'value') }
GC.verify_compaction_references(double_heap: true, toward: :empty)

alias_result = TumblerNative.call_alias('left', 'right')
assert.call(alias_result[0].equal?(alias_result[3]) && !alias_result[0].equal?(alias_result[1]), 'returned String alias identity and distinct constructions')
borrowed = +'borrowed'
assert.call(TumblerNative.call_borrowed(borrowed, 'other')[0].equal?(borrowed), 'borrowed return keeps original identity')
frozen_result = TumblerNative.call_frozen('value')
assert.call(frozen_result[0].frozen? && frozen_result[0].equal?(frozen_result[1]), 'frozen literal return keeps pooled identity')
args = %w[title body]
allocation_count = lambda do |name, arguments|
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
assert.call(allocation_count.call(:fusion_length, args) <= 2, 'fused String-returning call plus query allocates no heap objects')
assert.call(allocation_count.call(:call_nested, ['value']) <= 2, 'nested fused calls allocate no heap objects')
assert.call(allocation_count.call(:response_get, args) <= 202, 'GET allocates one String and one result Array')
assert.call(allocation_count.call(:response_head, args) <= 102, 'HEAD allocates only its result Array')
assert.call(allocation_count.call(:call_alias, args) <= 302, 'two distinct returned Strings and one Array')
assert.call(allocation_count.call(:response_rack_get, args) <= 602, 'GET graph materializes six observable objects')
assert.call(allocation_count.call(:response_rack_head, args) <= 502, 'HEAD graph materializes five observable objects')
graph_result = TumblerNative.call_graph(*args)
assert.call(graph_result[0].equal?(graph_result[1]) && graph_result[0]['page'].equal?(graph_result[2]), 'Hash and String aliases survive nested materialization')
assert.call(graph_result[0]['length'].equal?(graph_result[3]) && !graph_result[3].equal?(graph_result[4]), 'decimal aliases retained and separate conversions stay distinct')
[-2**62, -1, 0, 2**62 - 1, 2**100].each { |number| compare.call(:call_decimal, 'x', number) }
key_factory = lambda do
  key = Object.new
  key.define_singleton_method(:hash) { GC.start; GC.compact; 1 }
  key.define_singleton_method(:eql?) { |other| equal?(other) }
  key
end
key = key_factory.call
compare.call(:call_hash_key, key, 'text')
clone = TumblerNative.clone
clone.define_singleton_method(:response_page) { |a, b| 'clone page' }
assert.call(clone.response_get(*args)[0] == 'clone page', 'copied native entry dispatches through actual receiver')
TumblerNative.define_singleton_method(:unrelated_method) { 9 }
assert.call(allocation_count.call(:fusion_length, args) <= 2, 'unrelated method addition does not disable fusion')
old_compact = GC.auto_compact
begin
  GC.auto_compact = true
  GC.stress = true
  3.times do
    compare.call(:response_get, +'é', +'世界')
    compare.call(:response_rack_get, +'é', +'世界')
    compare.call(:response_rack_head, +'é', +'世界')
    compare.call(:call_graph, +'é', +'世界')
    compare.call(:call_alias, +'a', +'b')
    compare.call(:call_borrowed, borrowed, +'value')
  end
ensure
  GC.stress = false
  GC.auto_compact = old_compact
end
assert.call(allocation_count.call(:fusion_length, args) <= 2, 'method entry snapshots remain valid through compaction')

manifest = JSON.parse(File.read(File.join(output, 'manifest.json')))
plans = manifest.fetch('call_fusion_paths').to_h { |plan| [plan.fetch('name'), plan] }
%w[response_get response_head response_rack_get response_rack_head call_graph fusion_length call_middle call_nested call_alias call_borrowed call_frozen call_dead call_overflow].each do |name|
  assert.call(plans.key?(name), "fused plan for #{name}")
end
%w[call_count_16 call_depth_5 call_depth_6 call_objects_64 call_dead_argument call_dead_array call_dead_conversion call_array_dag].each do |name|
  assert.call(plans.key?(name), "bounded fused plan for #{name}")
end
%w[call_branch call_bad_arity call_recursive call_arguments call_exception call_dynamic_hash call_count_17 call_depth_7 call_depth_8 call_objects_65].each do |name|
  assert.call(!plans.key?(name), "fusion boundary for #{name}")
end
assert.call(plans['response_head']['original_queries'] == 2 && plans['response_head']['distinct_lengths'] == 1, 'two queries share one length')
assert.call(plans['response_head']['virtual_constructions'] == 6 && plans['response_head']['distinct_construction_checks'] == 3, 'construction graph retains all points while sharing equal checks')
%w[replace private protected remove undef prepend between_calls hook decimal decimal_private decimal_protected decimal_nonstring hash_methods].each do |probe|
  stdout, stderr, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'guard-probe.rb'), output, probe)
  assert.call(status.success? && stdout.include?('PASS:'), "isolated callee dependency #{probe}: #{stderr}")
end
stdout, stderr, status = Open3.capture3({ 'TUMBLER_LOOKUP_BUILD_ID_FOR_TEST' => '00' * 20 },
                                       RbConfig.ruby, File.join(root, 'compiler/tumbler.rb'), source, "#{output}-mismatch")
assert.call(status.success?, "build deliberately mismatched bridge: #{stderr}")
FileUtils.cp(source, File.join("#{output}-mismatch", 'input.rb'))
stdout, stderr, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'guard-probe.rb'), "#{output}-mismatch", 'mismatch')
assert.call(status.success? && stdout.include?('PASS:'), "mismatched ELF bridge stays generic: #{stderr}")
report = { schema_version: 1, runtime: RUBY_DESCRIPTION, count: checks.length,
           compiler_manifest: manifest, checks: checks }
File.write(File.join(root, 'benchmarks/results/call-verification.json'), JSON.pretty_generate(report) + "\n")
puts "PASS: #{checks.length} call-fusion differential and boundary checks"
