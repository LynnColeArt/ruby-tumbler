# frozen_string_literal: true
require 'json'
require 'weakref'
require 'timeout'
require '/tumbler/tests/class_roots_fixture'
require '/tumbler/compiler/class_loader'
info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: '/tumbler/tests/class_roots_fixture.rb')
stats = TumblerClassNative.method(:stats)
rooted = info[:manifest].fetch('frame_roots')
checks = 0
assert = ->(value, label) { raise label unless value; checks += 1 }
instance = RootsFixture.new
make_receiver = ->(label) do
  receiver = Object.new
  receiver.define_singleton_method(:build) { (label + 'x' * 1000).dup }
  receiver.define_singleton_method(:observe) { |value| @weak = WeakRef.new(value); nil }
  receiver.define_singleton_method(:weak) { @weak }
  receiver.define_singleton_method(:collect) { GC.start(full_mark: false); GC.compact; nil }
  receiver
end
receiver = make_receiver.call('nested')
receiver.define_singleton_method(:pause) { GC.start; GC.compact; nil }
assert.call(instance.hold(receiver).equal?(receiver.weak.__getobj__), 'GC identity in native-only local')
tree = instance.nested(receiver, 20)
20.times do
  assert.call(tree[0].start_with?('nested'), 'nested frame kept local')
  tree = tree[1]
end
assert.call(tree.start_with?('nested'), 'deepest frame')
assert.call(stats.call[:active_frames] == 0, 'nested cleanup')
assert.call(!rooted || stats.call[:peak_frames] >= 21, 'nested root frames linked')
minor_before = GC.stat(:minor_gc_count)
30.times { assert.call(instance.hold(receiver).equal?(receiver.weak.__getobj__), 'repeated GC identity') }
receiver.define_singleton_method(:pause) { GC.start(full_mark: false); nil }
30.times { assert.call(instance.hold(receiver).equal?(receiver.weak.__getobj__), 'minor GC identity') }
assert.call(GC.stat(:minor_gc_count) > minor_before, 'minor collection exercised')
GC.stress = true
begin
  4.times { assert.call(instance.hold(receiver).equal?(receiver.weak.__getobj__), 'stress GC identity') }
ensure
  GC.stress = false
end
# Two suspended native frames resume out of insertion order. The first exits
# while the second is still linked; GC must still visit the remaining frame.
events = Queue.new
gates = [Queue.new, Queue.new]
receivers = [make_receiver.call('first'), make_receiver.call('second')]
receivers.each_with_index do |object, index|
  object.define_singleton_method(:pause) { events << index; gates[index].pop; GC.start; GC.compact; nil }
end
threads = [Thread.new { instance.hold(receivers[0]) }]
assert.call(Timeout.timeout(5) { events.pop } == 0, 'older frame entered first')
threads << Thread.new { instance.hold(receivers[1]) }
assert.call(Timeout.timeout(5) { events.pop } == 1, 'younger frame entered second')
assert.call(stats.call[:active_frames] == (rooted ? 2 : 0), 'two suspended frames')
gates[0] << true
first = Timeout.timeout(5) { threads[0].value }
assert.call(first.equal?(receivers[0].weak.__getobj__), 'first suspended identity')
assert.call(stats.call[:active_frames] == (rooted ? 1 : 0), 'out-of-order unlink preserves second frame')
GC.start(full_mark: false)
GC.verify_compaction_references(double_heap: true, toward: :empty)
gates[1] << true
second = Timeout.timeout(5) { threads[1].value }
assert.call(second.equal?(receivers[1].weak.__getobj__), 'second suspended identity')
assert.call(stats.call[:active_frames] == 0, 'threads fully unlinked')
# Exception/interrupt exits also unlink before their C stack frames disappear.
receiver.define_singleton_method(:pause) { raise ArgumentError, 'expected' }
20.times do
  begin
    instance.hold(receiver)
    raise 'exception lost'
  rescue ArgumentError => error
    assert.call(error.message == 'expected', 'exception propagated')
  end
end
assert.call(stats.call[:active_frames] == 0, 'exception cleanup')
receiver.define_singleton_method(:pause) { events << :blocked; sleep }
thread = Thread.new { instance.hold(receiver) }
thread.report_on_exception = false
Timeout.timeout(5) { events.pop }
thread.raise(Interrupt)
begin
  Timeout.timeout(5) { thread.value }
  raise 'interrupt lost'
rescue Interrupt
  checks += 1
end
assert.call(stats.call[:active_frames] == 0, 'interrupt cleanup')
GC.start
GC.compact
puts JSON.generate(checks: checks, rooted: rooted, stats: stats.call,
                   minor_collections: GC.stat(:minor_gc_count) - minor_before)
