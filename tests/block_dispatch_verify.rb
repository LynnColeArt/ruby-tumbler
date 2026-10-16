# frozen_string_literal: true
require 'json'
require 'timeout'
require_relative 'block_dispatch_fixture'
require_relative '../compiler/class_loader'
directory, probe = ARGV
probe ||= 'normal'
core_send = BasicObject.instance_method(:__send__)
if probe == 'startup-replace'
  BasicObject.define_method(:__send__) { |*_args| raise 'changed internal send' }
elsif probe == 'startup-alias'
  BasicObject.send(:alias_method, :__send__, :__id__)
elsif probe == 'startup-prepend'
  BasicObject.prepend(Module.new { def __send__(*); raise 'prepended send'; end })
elsif probe == 'trace-before'
  TracePoint.new(:call) {}.enable { 1.to_s }
end
GC.stress = true if probe == 'gc-load'
BlockDispatchFixture.instance_methods(false).each { |name| BlockDispatchFixture.send(:alias_method, "ruby_#{name}", name) }
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('block_dispatch_fixture.rb', __dir__))
GC.stress = false
host = BlockDispatchFixture.new
reference = info[:originals] || {}
# These forwarding methods have no special original-body fallback, so retain
# their Ruby definitions independently of whether the C unit captured handles.
raise 'missing original methods' unless reference.key?('implicit')
checks = 0
check = ->(ok, label) { raise label unless ok; checks += 1 }
capture = ->(&body) { [:value, body.call] rescue [:error, $!.class.name, $!.message] }
install = ->(receiver, result = :received) do
  receiver.define_singleton_method(:receive) { |value, amount: nil, &given| [result, value, amount, given] }
end
install.call(host)
block = proc { :held }
compare = ->(name, *args, **kw, &given) do
  expected = capture.call { host.public_send("ruby_#{name}", *args, **kw, &given) }
  actual = capture.call { host.public_send(name, *args, **kw, &given) }
  check.call(actual == expected, "#{name} differs: #{actual.inspect}/#{expected.inspect}")
end
%w[implicit self_call plain].each do |name|
  host.singleton_class.send(:private, :receive)
  compare.call(name, 7, &block)
  host.singleton_class.send(:protected, :receive)
  compare.call(name, 7, &nil)
  host.singleton_class.send(:public, :receive)
  compare.call(name, 7, &block)
end
receiver = Object.new
install.call(receiver)
compare.call('explicit', receiver, 7, amount: 9, &block)
receiver.singleton_class.send(:private, :receive)
compare.call('explicit', receiver, 7, &block)
receiver.singleton_class.send(:protected, :receive)
compare.call('explicit', receiver, 7, &block)
receiver.singleton_class.send(:public, :receive)
compare.call('explicit', receiver, 7, &nil)
# Caller Proc identity, subclass behavior and keyword delivery through a yield.
host.define_singleton_method(:receive) { |value, amount: nil, &given| [given, given.call(value, amount: amount)] }
subproc = Class.new(Proc).new { |value, amount:| [value, amount] }
compare.call('implicit', 3, amount: 8, &subproc)
held = host.implicit(3, &subproc)[0]
check.call(held.equal?(subproc), 'Proc subclass identity')
marker = Object.new
retainer = proc { marker }
host.define_singleton_method(:receive) { |*_args, **_kw, &given| given }
held = host.implicit(3, &retainer)
GC.start; GC.verify_compaction_references(double_heap: true, toward: :empty)
check.call(held.equal?(retainer) && held.binding.local_variable_get(:marker).equal?(marker), 'retained binding identity')
host.singleton_class.send(:private, :receive)
before = info[:stats].call
check.call(host.implicit(3, &subproc).equal?(subproc), 'private Proc subclass identity')
singleton_proc = proc { marker }
singleton_proc.define_singleton_method(:to_proc) { raise 'Proc conversion should be bypassed' }
check.call(host.implicit(3, &singleton_proc).equal?(singleton_proc), 'singleton Proc identity')
check.call(info[:stats].call[:block_private_calls] == before[:block_private_calls], 'normalizing private primitive used for non-base Proc')
check.call(host.method(:implicit).parameters == reference.fetch('implicit').parameters, 'Ruby signature metadata')
check.call(host.method(:implicit).arity == reference.fetch('implicit').arity, 'Ruby arity metadata')
# No application __send__/send override may intercept the compiler's private
# primitive. Target dispatch still resolves receive at the moment of the call.
host.define_singleton_method(:__send__) { |*_args| raise 'application send intercepted' }
host.define_singleton_method(:send) { |*_args| raise 'application send intercepted' }
check.call(host.implicit(3, &retainer).equal?(retainer), 'application send override intercepted')
host.singleton_class.send(:remove_method, :__send__)
host.singleton_class.send(:remove_method, :send)
install.call(receiver)
converter = Object.new
calls = 0
converter.define_singleton_method(:to_proc) do
  calls += 1
  install.call(receiver, :converted)
  block
end
receiver.define_singleton_method(:block) { converter }
expected = reference.fetch('conversion').bind_call(host, receiver, 8)
install.call(receiver)
actual = host.conversion(receiver, 8)
check.call(actual == expected && calls == 2, 'to_proc conversion or dispatch repeated')
# A later argument replaces the target after receiver and earlier arguments
# were evaluated. Native dispatch must observe it without repeating those calls.
events = []
callback = Object.new
callback.define_singleton_method(:target) { events << :target; receiver }
callback.define_singleton_method(:value) { events << :value; 4 }
callback.define_singleton_method(:amount) { events << :amount; install.call(receiver, :late); 8 }
install.call(receiver)
check.call(host.ordered(callback, &block) == [:late, 4, 8, block] && events == %i[target value amount], 'argument order or late replacement')
# Missing/undefined targets retain the original Ruby call-site reason.
host.singleton_class.send(:remove_method, :receive)
compare.call('implicit', 3, &block)
compare.call('self_call', 3, &block)
host.define_singleton_method(:method_missing) { |name, *args, **kw, &given| [name, args, kw, given] }
compare.call('implicit', 3, amount: 9, &block)
install.call(host)
host.singleton_class.send(:undef_method, :receive)
compare.call('implicit', 3, &block)
install.call(host)
host.singleton_class.send(:remove_method, :method_missing)
# Context-sensitive operations keep the actual Ruby call site.
check.call(host.context(receiver, &proc { self }).equal?(receiver), 'instance_eval block self')
# Existing return/break/Fiber ownership must also survive implicit private sends.
host.define_singleton_method(:receive) { |*_args, **_kw, &given| given.call }
host.singleton_class.send(:private, :receive)
returned = -> do
  host.implicit(3) { return :returned }
  :lost
end
check.call(returned.call == :returned, 'nonlocal return')
check.call(host.implicit(3) { break :broken } == :broken, 'break')
check.call(capture.call { host.implicit(3) { raise ArgumentError, 'expected' } } == [:error, 'ArgumentError', 'expected'], 'exception')
fiber = Fiber.new { host.implicit(3) { Fiber.yield(:paused); :resumed } }
check.call(fiber.resume == :paused, 'Fiber suspend')
GC.start; GC.compact
check.call(fiber.resume == :resumed, 'Fiber resume')
check.call(info[:stats].call[:active_frames] == 0, 'frame cleanup')
ready = Queue.new
thread = Thread.new { host.implicit(3) { ready << :ready; sleep } }
thread.report_on_exception = false
check.call(Timeout.timeout(5) { ready.pop } == :ready, 'thread suspended')
GC.start; GC.compact
thread.raise(Interrupt)
begin
  Timeout.timeout(5) { thread.value }
  raise 'interrupt lost'
rescue Interrupt
  checks += 1
end
check.call(info[:stats].call[:active_frames] == 0, 'interrupt frame cleanup')
if probe == 'trace-after'
  before = info[:stats].call
  TracePoint.new(:call) {}.enable { host.implicit(3, &block) }
  host.implicit(3, &block)
  after = info[:stats].call
  check.call(after[:block_private_calls] == before[:block_private_calls] && after[:block_public_calls] == before[:block_public_calls], 'tracing history did not disable direct block calls')
end
stats = info[:stats].call
manifest = info[:manifest]
active = manifest.dig('block_dispatch', 'enabled') && manifest['direct_calls'] && manifest.dig('lookup', 'available') && manifest.dig('lookup', 'expected_build_id') != '00' * 20 && probe != 'trace-before'
check.call((stats[:block_public_calls] > 0) == active, 'public block control not exercised')
private_active = active && manifest.dig('block_dispatch', 'private_calls') && !probe.start_with?('startup-')
check.call((stats[:block_private_calls] > 0) == private_active, 'private block control not exercised')
check.call(!stats[:block_sender_available], 'changed core sender accepted') if probe.start_with?('startup-')
puts JSON.generate(checks: checks, stats: stats)
