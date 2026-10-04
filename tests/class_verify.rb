# frozen_string_literal: true
require 'json'
require 'timeout'
require '/tumbler/tests/class_fixture'
require '/tumbler/compiler/class_loader'
baseline = ClassFixture.instance_methods(false).to_h { |n| [n, ClassFixture.instance_method(n)] }
baseline.merge!(ClassFixture.private_instance_methods(false).to_h { |n| [n, ClassFixture.instance_method(n)] })
info = Tumbler::ClassLoader.install('/tumbler/build/class-tests', source: '/tumbler/tests/class_fixture.rb')
checks = 0
assert = ->(value, message) { raise message unless value; checks += 1 }
values = [nil, false, true, 0, -1, 2**100, 'text', [], {}, Object.new]
values.each do |value|
  instance = ClassFixture.new(value)
  assert.call(instance.set_read(value).equal?(value), 'ivar identity')
  assert.call(instance.and_value(value).equal?(baseline[:and_value].bind_call(instance, value)), 'and operand semantics')
  assert.call(instance.or_value(value).equal?(baseline[:or_value].bind_call(instance, value)), 'or operand semantics')
  assert.call(instance.self_private.equal?(value), 'literal self permits private')
  assert.call(instance.implicit_private.equal?(value), 'implicit private')
  assert.call(instance.external_protected(ClassFixture.new(value)).equal?(value), 'protected receiver context')
  begin
    instance.external_private(instance)
    raise 'external private unexpectedly allowed'
  rescue NoMethodError
    checks += 1
  end
end
receiver = Object.new
def receiver.receive(value, amount:)
  [value, amount]
end
def receiver.options(options)
  options
end
def receiver.next_value
  17
end
instance = ClassFixture.new
assert.call(instance.forward(receiver, 5) == [5,3], 'keyword flag')
assert.call(instance.positional_hash(receiver) == {amount:3}, 'positional hash conversion')
assert.call(instance.ordered(receiver) == [17,17], 'left-to-right ivar writes')
assert.call(instance.constant_value.equal?(ClassFixture::TOKEN), 'lexical constant')
old = ClassFixture.send(:remove_const, :TOKEN)
replacement = Object.new
ClassFixture.const_set(:TOKEN, replacement)
assert.call(instance.constant_value.equal?(replacement), 'constant replacement')
assert.call(instance.literal.equal?(baseline[:literal].bind_call(instance)), 'frozen literal interning')
assert.call(instance.fallback([1,2]) == [2,4] && ClassFixture.instance_method(:fallback).source_location, 'unsupported body left in Ruby')
assert.call(!instance.frame_fallback && instance.frame_fallback { true } && ClassFixture.instance_method(:frame_fallback).source_location, 'block frame remains in Ruby')
def receiver.value=(_value)
  :different_setter_return
end
assert.call(instance.assignment_fallback(receiver, 7) == 7 && ClassFixture.instance_method(:assignment_fallback).source_location, 'assignment return remains in Ruby')
assert.call(instance.symbol_fallback == :"\0" && ClassFixture.instance_method(:symbol_fallback).source_location, 'NUL symbol remains in Ruby')
assert.call(!instance.indirect_frame_fallback && instance.indirect_frame_fallback { true } && ClassFixture.instance_method(:indirect_frame_fallback).source_location, 'indirect frame calls remain in Ruby')
assert.call(instance.regexp_fallback('ax', /x/).to_s == 'x' && ClassFixture.instance_method(:regexp_fallback).source_location, 'regexp frame remains in Ruby')
assert.call(instance.destructured_fallback([1,2]) == [1,2] && ClassFixture.instance_method(:destructured_fallback).source_location, 'destructuring remains in Ruby')
assert.call(ClassFixture.private_method_defined?(:secret), 'private installation')
assert.call(ClassFixture.protected_method_defined?(:protected_value), 'protected installation')
instance.freeze
begin
  instance.set_read(2)
  raise 'frozen write allowed'
rescue FrozenError
  checks += 1
end
original_exec = BasicObject.instance_method(:instance_exec)
BasicObject.define_method(:instance_exec) { |*| raise 'user override must not affect internal bridge' }
assert.call(ClassFixture.new(5).self_private == 5, 'captured binding primitive')
BasicObject.define_method(:instance_exec, original_exec)
def receiver.receive(value, amount:)
  GC.start
  GC.compact
  [value, amount]
end
100.times do
  value = 'x' * 1000
  assert.call(ClassFixture.new.forward(receiver, value)[0].equal?(value), 'compacting GC roots')
end
thread = Thread.new { ClassFixture.new.loop_until(1_000_000_000) }
sleep 0.02
thread.raise(Interrupt)
begin
  Timeout.timeout(2) { thread.value }
  raise 'thread not interrupted'
rescue Interrupt
  checks += 1
end
ClassFixture.define_method(:constant_value) { :changed }
assert.call(ClassFixture.new.constant_value == :changed, 'post-install Ruby override')
begin
  Tumbler::ClassLoader.install('/tumbler/build/class-tests', source: '/tumbler/tests/class_fixture.rb')
  raise 'stale install accepted'
rescue RuntimeError => error
  assert.call(error.message.include?('changed body/owner'), 'stale install rejects before mutations')
end
info[:originals].each { |name, method| ClassFixture.define_method(name, method) }
begin
  Tumbler::ClassLoader.install('/tumbler/build/class-tests', source: '/tumbler/tests/class_fixture.rb')
  raise 'repeated native unit load accepted'
rescue RuntimeError => error
  assert.call(error.message.include?('already loaded'), 'reinstall cannot replace unit context globals')
end
puts JSON.generate(checks: checks, compiled: info[:manifest]['methods'].map { |m| m['name'] }, rejected: info[:manifest]['rejected'])
