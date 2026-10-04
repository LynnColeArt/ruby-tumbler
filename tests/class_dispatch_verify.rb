# frozen_string_literal: true
require 'json'
require '/tumbler/tests/class_dispatch_fixture'
require '/tumbler/compiler/class_loader'
directory = ARGV.fetch(0, '/tumbler/build/dispatch-tests/direct')
info = Tumbler::ClassLoader.install(directory, source: '/tumbler/tests/class_dispatch_fixture.rb')
stats = TumblerClassNative.method(:stats)
checks = 0
assert = ->(condition, message) { raise message unless condition; checks += 1 }
# Error rendering includes source snippets; compare Ruby's structured error data.
outcome = ->(&block) do
  [:ok, block.call]
rescue Exception => error
  [:error, error.class, error.message.lines.first.chomp,
   error.respond_to?(:name) ? error.name : nil,
   error.respond_to?(:private_call?) ? error.private_call? : nil,
   error.respond_to?(:args) ? error.args : nil]
end
instance = DispatchFixture.new
compare = ->(name, *args) do
  expected = outcome.call { info[:originals].fetch(name.to_s).bind_call(instance, *args) }
  actual = outcome.call { instance.public_send(name, *args) }
  assert.call(actual == expected, "#{name}: #{actual.inspect} differs from #{expected.inspect}")
end
value = Object.new
receiver_class = Class.new do
  def accept(value = nil, amount: nil)
    amount ? [value, amount] : value
  end
  def respond_to?(*); raise 'must not call respond_to?'; end
  def respond_to_missing?(*); raise 'must not call respond_to_missing?'; end
end
receiver = receiver_class.new
%i[public protected private].each do |visibility|
  receiver_class.send(visibility, :accept)
  %i[explicit keyword mixed zero].each { |name| compare.call(name, *({zero: [receiver], explicit: [receiver, value], keyword: [receiver, value], mixed: [receiver, value]}[name])) }
end
receiver_class.send(:public, :accept)
receiver_class.send(:alias_method, :saved_accept, :accept)
receiver_class.send(:alias_method, :accept, :saved_accept)
compare.call(:explicit, receiver, value)
inherited = Class.new(receiver_class).new
compare.call(:keyword, inherited, value)
before = stats.call
assert.call(instance.explicit(receiver, value).equal?(value), 'direct result identity')
after = stats.call
direct = info[:manifest].fetch('direct_calls')
assert.call(after[direct ? :direct_calls : :context_calls] - before[direct ? :direct_calls : :context_calls] == 1, 'selected dispatch path active')
if direct && info[:manifest].key?('ordinary_calls')
  channel = info[:manifest]['ordinary_calls'] ? :ordinary_calls : :keyword_api_calls
  assert.call(after[channel] - before[channel] == 1, 'selected non-keyword API active')
end
%i[public protected private].each do |visibility|
  DispatchFixture.send(visibility, :accept)
  %i[implicit literal_self].each { |name| compare.call(name, value) }
  # An arbitrary receiver expression equal to self still has explicit visibility.
  compare.call(:explicit, instance, value)
end
DispatchFixture.send(:public, :accept)
%i[bare_missing call_missing].each { |name| compare.call(name) }
compare.call(:external_missing, receiver, value)
receiver_class.class_eval do
  def method_missing(name, *args, **keywords)
    [name, args, keywords]
  end
end
compare.call(:external_missing, receiver, value)
receiver_class.send(:undef_method, :accept)
compare.call(:keyword, receiver, value)
receiver_class.define_method(:accept) { |argument, amount: nil| [argument, amount, :redefined] }
compare.call(:keyword, receiver, value)
receiver_class.prepend(Module.new do
  def accept(*arguments, **keywords)
    [:prepended, super]
  end
end)
compare.call(:keyword, receiver, value)
receiver.define_singleton_method(:accept) { |argument, amount: nil| [argument, amount, :singleton] }
compare.call(:keyword, receiver, value)
receiver.singleton_class.send(:private, :accept)
compare.call(:keyword, receiver, value)
receiver.singleton_class.send(:public, :accept)
events = []
receiver.define_singleton_method(:first) { events << :first; 4 }
receiver.define_singleton_method(:second) { events << :second; 6 }
receiver.define_singleton_method(:accept) { |argument, amount:| events << [argument, amount]; events.dup }
expected = info[:originals]['ordered'].bind_call(instance, receiver)
events.clear
assert.call(instance.ordered(receiver) == expected && events == [:first, :second, [4,6]], 'evaluation order, exactly once')
receiver.define_singleton_method(:second) { events << :second; raise ArgumentError, 'argument failed' }
events.clear
actual = outcome.call { instance.ordered(receiver) }
assert.call(actual[1] == ArgumentError && events == [:first, :second], 'raising argument stops dispatch')
# Argument evaluation may change visibility. Both calls start from the same
# public state, then the last argument makes the eventual send private.
receiver.define_singleton_method(:second) { receiver.singleton_class.send(:private, :accept); 6 }
receiver.singleton_class.send(:public, :accept)
expected = outcome.call { info[:originals]['ordered'].bind_call(instance, receiver) }
receiver.singleton_class.send(:public, :accept)
before = stats.call
actual = outcome.call { instance.ordered(receiver) }
assert.call(actual == expected, 'visibility mutation in argument retained')
assert.call(stats.call[:context_calls] - before[:context_calls] >= 1, 'changed visibility uses context fallback')
receiver.singleton_class.send(:public, :accept)
receiver.define_singleton_method(:accept) { |argument, amount:| GC.start; GC.compact; [argument, amount] }
20.times do
  token = 'x' * 1000
  assert.call(instance.keyword(receiver, token)[0].equal?(token), 'compacting keyword roots')
end
GC.stress = true
begin
  4.times { assert.call(instance.keyword(receiver, value)[0].equal?(value), 'GC stress identity') }
ensure
  GC.stress = false
end
before = stats.call
compare.call(:nesting)
compare.call(:evaluate, instance)
after = stats.call
assert.call(after[:context_calls] - before[:context_calls] == (info[:manifest].fetch('lexical_constants', false) ? 2 : 3), 'lexical APIs retain Ruby context')
# Incoming blocks do not get forwarded by ordinary sends.
receiver.singleton_class.class_eval('def accept(*); block_given?; end')
assert.call(!instance.explicit(receiver, value) { true }, 'no implicit block forwarding')
receiver.singleton_class.class_eval('def accept(*args, **kwargs); [args, kwargs]; end')
positional = {amount: value}
compare.call(:explicit, receiver, positional)
actual = instance.explicit(receiver, positional)
assert.call(actual[0][0].equal?(positional) && actual[1].empty?, 'positional Hash stays positional')
receiver.singleton_class.class_eval('def accept(*); throw :done, :escaped; end')
assert.call(catch(:done) { instance.explicit(receiver, value) } == :escaped, 'nonlocal exit crosses native frame')
GC.start
GC.compact
puts JSON.generate(checks: checks, direct: direct, stats: stats.call)
