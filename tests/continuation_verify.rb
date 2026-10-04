# frozen_string_literal: true
require 'json'
require 'timeout'
require 'weakref'
require_relative 'continuation_fixture'
require_relative '../compiler/class_loader'

directory, mode, probe = ARGV
if probe == 'hook'
  def ContinuationFixture.method_added(name)
    if name == :step && !@hook_ran
      @hook_ran = true
      define_method(:step) { |value| value + 100 }
    end
  end
end
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('continuation_fixture.rb', __dir__))
receiver = ContinuationFixture.new
originals = info.fetch(:originals)
checks = []
assert = ->(condition, name) { raise "FAIL: #{name}" unless condition; checks << name }
stats = -> { TumblerClassNative.stats }
outcome = lambda do |operation|
  operation.call
rescue NoMethodError => error
  [error.class, error.name, error.args]
rescue StandardError => error
  [error.class, error.message]
end
compare = lambda do |name, seed, *arguments|
  calls = []
  callback = -> { calls << :called; seed }
  expected = outcome.call(-> { originals.fetch(name.to_s).bind_call(receiver, callback, *arguments) })
  assert.call(calls == [:called], "original prefix once #{name}")
  calls.clear
  actual = outcome.call(-> { receiver.public_send(name, callback, *arguments) })
  assert.call(calls == [:called] && actual == expected, "suffix result/prefix once #{name}/#{arguments.inspect}")
end

if probe
  calls = []
  callback = lambda do
    calls << :called
    case probe
    when 'replace' then ContinuationFixture.define_method(:step) { |value| value + 100 }
    when 'raise' then ContinuationFixture.define_method(:step) { |_| raise 'replaced step' }
    when 'singleton' then receiver.define_singleton_method(:step) { |value| value + 100 }
    when 'prepend' then ContinuationFixture.prepend(Module.new { def step(value) = value + 100 }) unless @prepended; @prepended = true
    when 'remove' then ContinuationFixture.send(:remove_method, :step) if ContinuationFixture.instance_methods(false).include?(:step)
    when 'undef' then ContinuationFixture.send(:undef_method, :step) if ContinuationFixture.instance_methods(false).include?(:step)
    when 'private', 'protected' then ContinuationFixture.send(probe, :step)
    when 'operator'
      unless @operator_changed
        Integer.class_eval { alias_method :continuation_original_plus, :+; def +(other) = continuation_original_plus(other).continuation_original_plus(10) }
        @operator_changed = true
      end
    when 'operator_private' then Integer.send(:private, :+)
    when 'inherit', 'subclass', 'hook' # Receiver/hook set before running the method.
    else raise "unknown probe #{probe}"
    end
    7
  end
  receiver = Class.new(ContinuationFixture).new if probe == 'inherit'
  receiver = Class.new(ContinuationFixture) { def step(value) = value + 100 }.new if probe == 'subclass'
  expected = outcome.call(-> { originals.fetch('graph').bind_call(receiver, callback, 3) })
  calls.clear
  before = stats.call
  actual = outcome.call(-> { receiver.graph(callback, 3) })
  after = stats.call
  assert.call(calls == [:called] && actual == expected, "mutation before suffix #{probe}")
  assert.call(after[:continuation_attempts] - before[:continuation_attempts] == 1, 'one suffix attempt') if %w[native mismatch registered].include?(mode)
  if probe == 'inherit' && mode != 'mismatch' && %w[native registered].include?(mode)
    assert.call(after[:continuation_typed] - before[:continuation_typed] == 1, 'inherited live lookup specializes')
  end
  puts JSON.generate(checks: checks.length, mode: mode, probe: probe, stats: after)
  exit
end

[-2**100, -2**62, -1, 0, 7, 2**62 - 2, 2**62 - 1, 2**100, nil, false, '7'].each do |seed|
  [-1, 0, 1, 32, 1023, 1024, 2049].each do |count|
    compare.call(:graph, seed, count)
    compare.call(:scalar, seed, count)
  end
  compare.call(:locals, nil, seed)
  compare.call(:ordered_arguments, nil, seed)
  compare.call(:flag, nil, seed)
  [-1, 0, 1].each { |condition| compare.call(:branches, nil, condition, seed) }
end
random = Random.new(20261004)
150.times do
  seed, count = random.rand(-1000..1000), random.rand(0..64)
  compare.call(:graph, seed, count)
  compare.call(:scalar, seed, count)
  compare.call(:branches, nil, seed, count)
  compare.call(:ordered_arguments, nil, seed)
end
[-1, 0, 1, 8, 1023, 1024, 1025].each do |count|
  compare.call(:maybe_assigned, nil, count)
  compare.call(:predicate_assignment, nil, count)
  compare.call(:nothing, nil, count)
end
compare.call(:escaped, nil, 'x')
callbacks = []
before = stats.call
result = catch(:done) { receiver.graph(-> { callbacks << :throw; throw :done, :escaped }, 32) }
assert.call(result == :escaped && callbacks == [:throw] && stats.call[:continuation_attempts] == before[:continuation_attempts], 'throw leaves prefix without suffix entry')
callbacks.clear
result = outcome.call(-> { receiver.graph(-> { callbacks << :raise; raise 'prefix exception' }, 32) })
assert.call(result == [RuntimeError, 'prefix exception'] && callbacks == [:raise], 'prefix exception is not retried')

# Unknown live values force fallback, retaining aliases and visible mutation.
value = +'x'
calls = []
assert.call(receiver.heap_fallback(->(input) { calls << input; input << 'y'; GC.start; GC.compact }, value) == 'xyxy' && calls == [value] && value == 'xy', 'heap alias sees one mutation after fallback')
calls.clear
assert.call(receiver.heap_checkpoint(->(input) { calls << input; GC.start; GC.compact; 7 }, value) == 8 && calls == [value], 'heap alias crosses prefix and scalar checkpoint')
assert.call(receiver.mutation(-> { :stored }, 7) == 8 && receiver.instance_variable_get(:@observed) == :stored, 'heap write commits before suffix')
factory = Object.new
factory.define_singleton_method(:make) do
  object = 'z' * 4096
  @weak = WeakRef.new(object)
  object
end
callbacks.clear
result = receiver.rooted_heap(-> { callbacks << :collect; GC.start; GC.verify_compaction_references(double_heap: true, toward: :empty); raise 'lost native alias' unless factory.instance_variable_get(:@weak).weakref_alive? }, factory)
assert.call(result == 'z' * 8192 && callbacks == [:collect], 'rooted heap local survives prefix collection with only a weak external reference')

enabled = %w[native mismatch registered].include?(mode)
before = stats.call
assert.call(receiver.graph(-> { 7 }, 1024) == 1031, 'work-budget result')
after = stats.call
assert.call(enabled ? after[:continuation_fallbacks] == before[:continuation_fallbacks] + 1 : after[:continuation_attempts] == 0, 'budget failure starts at checkpoint')
before = stats.call
assert.call(receiver.locals(-> {}, 2**62 - 1) == 2**63 - 1, 'overflow restores pre-suffix local values')
after = stats.call
assert.call(!enabled || after[:continuation_fallbacks] == before[:continuation_fallbacks] + 1, 'overflow records suffix fallback')

# Suspend inside the effect, then collect and mutate lookup from another thread.
entered, resume = Queue.new, Queue.new
events = []
worker = Thread.new { receiver.graph(-> { events << :enter; entered << true; resume.pop; events << :resume; 7 }, 3) }
entered.pop
ContinuationFixture.define_method(:step) { |value| value + 100 }
GC.start
GC.compact
resume << true
assert.call(Timeout.timeout(2) { worker.value } == 307 && events == [:enter, :resume], 'suspended prefix rechecks lookup on resume')
ContinuationFixture.define_method(:step, originals.fetch('step'))

GC.stress = true
2.times { compare.call(:scalar, 2**62 - 1, 1) }
GC.stress = false
GC.verify_compaction_references(double_heap: true, toward: :empty)
events.clear
worker = Thread.new { receiver.graph(-> { events << :called; 7 }, 1_000_000_000) }
worker.report_on_exception = false
sleep 0.02
worker.raise(Interrupt)
begin
  Timeout.timeout(2) { worker.value }
  raise 'generic suffix was not interruptible'
rescue Interrupt
  assert.call(events == [:called], 'cancelled suffix never repeats prefix')
ensure
  worker.kill if worker.alive?
end

manifest = info.fetch(:manifest)
plans = manifest.fetch('semantic_pipeline').fetch('continuations').to_h { |plan| [plan['name'], plan] }
if enabled
  %w[graph scalar locals branches ordered_arguments flag nothing heap_checkpoint heap_fallback mutation predicate_assignment].each do |name|
    assert.call(plans.key?(name), "planned continuation #{name}")
  end
  assert.call(plans['graph']['live_inputs'] == %w[seed count] && plans['branches']['live_inputs'] == %w[condition seed], 'definite assignment determines live scalar inputs')
  assert.call(plans['graph']['prefix_statements'] == 1 && plans['graph']['typed_calls']['calls'].length == 1, 'entire loop tail specializes after callback result')
  assert.call(!plans.key?('escaped'), 'escaping String remains generic')
  assert.call(stats.call[:continuation_integer] > 0 && (mode == 'mismatch' ? stats.call[:continuation_typed] == 0 : stats.call[:continuation_typed] > 0), 'selected continuation modes actually execute')
else
  assert.call(plans.empty? && stats.call[:continuation_attempts] == 0, 'disabled continuation control')
end
assert.call(stats.call[:active_frames] == 0, 'exception/throw/interruption clean rooted frames')
puts JSON.generate(checks: checks.length, mode: mode, stats: stats.call)
