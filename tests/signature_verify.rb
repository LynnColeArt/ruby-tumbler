# frozen_string_literal: true
require 'json'
require 'timeout'
require_relative 'signature_fixture'
require_relative '../compiler/class_loader'
info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: File.expand_path('signature_fixture.rb', __dir__))
checks = 0
check = ->(ok, label) { raise label unless ok; checks += 1 }
host = SignatureFixture.new
capture = ->(&block) { [:value, block.call] rescue [:error, $!.class.name, $!.message] }
original = ->(name, *args, **kw, &block) { info[:originals].fetch(name).bind_call(host, *args, **kw, &block) }
kw_cases = [{}, {required: nil}, {required: Object.new}, {required: 8, amount: nil, flag: true}, {required: 3, extra: 2}, {extra: 2}, {'required'=>2}, {required: 3, 'amount'=>8}]
[[], [1], [1, 2], [1, 2, 3], [{required: 3}]].each do |args|
  kw_cases.each do |kw|
    expected = capture.call { original.call('keyword', *args, **kw) }
    actual = capture.call { host.keyword(*args, **kw) }
    check.call(actual == expected, "keywords differ #{args.inspect}/#{kw.inspect}: #{actual.inspect}/#{expected.inspect}")
    copy = kw.dup
    capture.call { host.keyword(*args, **kw) }
    check.call(kw == copy, 'keyword input mutated')
  end
end
check.call(host.ordered(1, required: 2) == [1, nil, 2], 'interleaved declarations')
[{}, {first: 1}, {second: 2}, {first: nil, second: Object.new}, {first: 1, second: 2, amount: nil, optional: false}, {first: 1, second: 2, extra: nil}].each do |kw|
  check.call(capture.call { host.only_keywords(**kw) } == capture.call { original.call('only_keywords', **kw) }, 'keyword-only signature')
end
[{}, {required: 2, amount: 9}.freeze].each do |kw|
  check.call(capture.call { host.keyword(1, **kw) } == capture.call { original.call('keyword', 1, **kw) }, 'frozen keyword hash')
end
block = ->(v) { v }
check.call(host.block_value(&block).equal?(block), 'Proc identity')
check.call(host.block_value.nil?, 'absent block')
check.call(host.block_value(&nil).nil?, 'explicit nil block')
retained = host.block_value { :retained }
GC.start; GC.verify_compaction_references(double_heap: true, toward: :empty)
check.call(retained.call == :retained, 'retained caller block')
receiver = Object.new
receiver.define_singleton_method(:receive) { |value, amount: nil, &given| [value, amount, given] }
receiver.define_singleton_method(:block) { block }
receiver.define_singleton_method(:touch) { |value| GC.start; GC.compact; value }
check.call(host.forwarded(receiver, 4, amount: 8, &block) == [4, 8, block], 'forward keywords and block')
check.call(host.forwarded(receiver, 4) == [4, 7, nil], 'forward default without block')
check.call(host.forwarded_expression(receiver, 4) == [4, nil, block], 'block expression')
check.call(host.body_effect(receiver, value: block, &block) == [block, nil, block], 'roots across GC')
# A conversion callback changes dispatch after arguments have been evaluated.
converter = Object.new
converter.define_singleton_method(:to_proc) do
  receiver.define_singleton_method(:receive) { |value, amount: nil, &given| [:changed, value, amount, given] }
  block
end
check.call(host.forwarded(receiver, 6, &converter) == [:changed, 6, 7, block], 'conversion before dispatch')
receiver.define_singleton_method(:receive) { |value, &given| [:old, value, given] }
receiver.define_singleton_method(:block) { converter }
check.call(host.forwarded_expression(receiver, 9) == [:changed, 9, nil, block], 'in-body conversion changes dispatch')
receiver.singleton_class.send(:private, :receive)
check.call(capture.call { host.forwarded(receiver, 6, &block) } == capture.call { original.call('forwarded', receiver, 6, &block) }, 'private forwarding')
receiver.singleton_class.send(:public, :receive)
receiver.define_singleton_method(:receive) { |*_args, **_kw, &given| given.call }
nonlocal = -> do
  host.forwarded(receiver, 0) { return :returned }
  :lost
end
check.call(nonlocal.call == :returned, 'nonlocal return')
check.call(info[:stats].call[:active_frames] == 0, 'return unlinked roots')
result = host.forwarded(receiver, 0) { break :broken }
check.call(result == :broken, 'break exits original call')
check.call(info[:stats].call[:active_frames] == 0, 'break unlinked roots')
check.call(capture.call { host.forwarded(receiver, 0, &-> { raise ArgumentError, 'block error' }) } == [:error, 'ArgumentError', 'block error'], 'block exception')
check.call(info[:stats].call[:active_frames] == 0, 'exception unlinked roots')
fiber = Fiber.new { host.forwarded(receiver, 0) { Fiber.yield(:paused); :resumed } }
check.call(fiber.resume == :paused, 'fiber suspended')
check.call(info[:stats].call[:active_frames] == (info[:manifest]['frame_roots'] ? 1 : 0), 'fiber frame rooted')
GC.start; GC.compact
check.call(fiber.resume == :resumed, 'fiber resumed')
check.call(info[:stats].call[:active_frames] == 0, 'fiber unlinked')
# The original-body fallback must retain the caller's keyword flag too.
Array.define_method(:reject) { |&given| given.call('x'); [] }
check.call(host.predicate([1], ignored: 2, &block) == [], 'keyword original-body fallback')
check.call(capture.call { host.predicate([1], unknown: 2) } == capture.call { original.call('predicate', [1], unknown: 2) }, 'keyword fallback rejects extras')
check.call(info[:stats].call[:active_frames] == 0, 'final root cleanup')
check.call(info[:manifest]['rejected'].map { |row| row['name'] }.sort == %w[bad_anonymous bad_default bad_frame bad_rest], 'unsupported signatures remain rejected')
puts JSON.generate(checks: checks, stats: info[:stats].call)
