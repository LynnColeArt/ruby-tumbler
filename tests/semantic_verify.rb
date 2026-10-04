# frozen_string_literal: true
require 'json'
require 'timeout'
require_relative 'semantic_fixture'
require_relative '../compiler/class_loader'

directory, mode, probe = ARGV
if probe == 'hook'
  def SemanticFixture.method_added(name)
    if name == :step && !@semantic_hook_ran
      @semantic_hook_ran = true
      define_method(:step) { |value| value + 100 }
    end
  end
end
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('semantic_fixture.rb', __dir__))
receiver = SemanticFixture.new
checks = []
assert = ->(condition, name) { raise "FAIL: #{name}" unless condition; checks << name }
originals = info.fetch(:originals)
outcome = lambda do |operation|
  operation.call
rescue NoMethodError => error
  [error.class, error.name, error.args]
rescue StandardError => error
  [error.class, error.message]
end
compare = lambda do |name, *arguments|
  expected = outcome.call(-> { originals.fetch(name.to_s).bind_call(receiver, *arguments) })
  actual = outcome.call(-> { receiver.public_send(name, *arguments) })
  assert.call(expected == actual, "#{name}/#{arguments.inspect}")
end

if probe
  case probe
  when 'replace', 'remove', 'undef', 'private', 'protected'
    case probe
    when 'replace' then SemanticFixture.define_method(:step) { |value| value + 100 }
    when 'remove' then SemanticFixture.send(:remove_method, :step)
    when 'undef' then SemanticFixture.send(:undef_method, :step)
    else SemanticFixture.send(probe, :step)
    end
  when 'prepend'
    SemanticFixture.prepend(Module.new { def step(value) = value + 100 })
  when 'singleton'
    receiver.define_singleton_method(:step) { |value| value + 100 }
  when 'inherit'
    receiver = Class.new(SemanticFixture).new
  when 'subclass'
    receiver = Class.new(SemanticFixture) { def step(value) = value + 100 }.new
  when 'operator'
    Integer.class_eval { alias_method :semantic_original_plus, :+; def +(other) = semantic_original_plus(other).semantic_original_plus(10) }
  when 'operator_private'
    Integer.send(:private, :+)
  when 'missing'
    SemanticFixture.send(:remove_method, :step)
    SemanticFixture.define_method(:method_missing) { |name, *arguments| name == :step ? arguments[0] + 100 : super(name, *arguments) }
  when 'hook' # Installed above, before the native definitions invoke the hook.
  else raise "unknown probe #{probe}"
  end
  compare.call(:chain, 3)
  compare.call(:branch, 3)
  GC.verify_compaction_references(double_heap: true, toward: :empty)
  compare.call(:chain, 7)
  puts JSON.generate(checks: checks.length, probe: probe, stats: TumblerClassNative.stats)
  exit
end

[-2**100, -2**62, -2**61, -1, 0, 1, 255, 2**61, 2**62 - 1, 2**100, nil, false, 1.5, '3'].each do |value|
  %i[chain branch immediate escaped].each { |name| compare.call(name, value) }
end
random = Random.new(20261004)
300.times do
  value = random.rand(-1_000_000..1_000_000)
  %i[chain branch immediate].each { |name| compare.call(name, value) }
end
[-1, 0, 1, 32, 1024, 2048, 2049, 3000].each { |count| compare.call(:fold, 7, count) }
compare.call(:fold)
compare.call(:fold, 2)
compare.call(:constant)
compare.call(:context)
compare.call(:keyword_barrier, 3)
sink = Object.new
def sink.accept(value, amount:) = [value, amount]
compare.call(:keyword, sink, Object.new)
%i[chain fold].each do |name|
  compare.call(name, *Array.new(3, 1))
end

# The effectful method cannot be restarted on overflow or budget failure.
[1, 2**62 - 1, 2**100].each do |value|
  calls = 0
  callback = -> { calls += 1; :observed }
  expected = originals.fetch('chain').bind_call(receiver, value)
  assert.call(receiver.effect(callback, value) == expected && calls == 1, 'callback runs once')
  calls = 0
  assert.call(receiver.mutation(callback, value) == expected && calls == 1 && receiver.instance_variable_get(:@value) == :observed, 'mutation boundary runs once')
end
calls = 0
assert.call(outcome.call(-> { receiver.effect(-> { calls += 1; raise 'callback error' }, 3) }) == [RuntimeError, 'callback error'] && calls == 1, 'callback exception runs once')
callback = -> { SemanticFixture.define_method(:step) { |value| value + 100 } }
assert.call(receiver.effect(callback, 3) == 406, 'callback invalidates the next region before entry')
SemanticFixture.define_method(:step, originals.fetch('step')) # Deliberately leaves dependency guard invalid.
compare.call(:chain, 3)

semantic = JSON.parse(File.read("#{directory}/semantic-ir.json"))
summaries = semantic.fetch('summaries').to_h { |entry| [entry.fetch('name'), entry] }
%w[effect mutation constant keyword keyword_barrier context escaped].each do |name|
  assert.call(!summaries[name]['guarded_integer'] && !summaries[name]['guarded_calls'], "effect boundary #{name}")
end
assert.call(summaries['effect']['generic_effects'].include?('callback') && summaries['mutation']['generic_effects'].include?('heap_write'), 'conservative effects survive analysis')
body = semantic.fetch('methods').find { |method| method['name'] == 'keyword' }.fetch('body').fetch('body').first
assert.call(body['op'] == 'ruby_send' && body['dispatch'] == 'explicit' && body['keywords'].length == 1, 'keyword call preserved before lowering')
body = semantic.fetch('methods').find { |method| method['name'] == 'constant' }.fetch('body').fetch('body').first
assert.call(body['op'] == 'lexical_constant' && body['path'] == 'TOKEN', 'lexical constant preserved before lowering')
stats = TumblerClassNative.stats
assert.call(mode == 'native' ? stats[:typed_regions] > 0 && stats[:integer_regions] > 0 : stats[:typed_regions] == 0 && stats[:integer_regions] == 0, 'selected control exercised')
if mode == 'native'
  assert.call(summaries['chain']['guarded_calls']['calls'].length == 2, 'shared call-graph specialization')
  ir = File.read("#{directory}/methods.ll").scan(/define (?:hidden|internal) i32 @tumbler_typed_.*?^}/m).join("\n")
  assert.call(!ir.include?('@class_bridge') && !ir.include?('@tumbler_immediate'), 'unboxed interior has no bridges or boxing')
end

GC.stress = true
3.times { compare.call(:chain, 2**100) }
GC.stress = false
GC.verify_compaction_references(double_heap: true, toward: :empty)
compare.call(:fold, 7, 32)
worker = Thread.new { receiver.fold(7, 1_000_000_000) }
worker.report_on_exception = false
sleep 0.02
worker.raise(Interrupt)
begin
  Timeout.timeout(2) { worker.value }
  raise 'loop did not cancel'
rescue Interrupt
  assert.call(true, 'budget fallback remains interruptible')
ensure
  worker.kill if worker.alive?
end
puts JSON.generate(checks: checks.length, mode: mode, stats: stats)
