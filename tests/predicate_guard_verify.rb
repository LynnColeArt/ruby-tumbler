# frozen_string_literal: true
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'

directory, operator, action = ARGV
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('predicate_fixture.rb', __dir__))
host = PredicateFixture::Host.new
target = PredicateFixture::Target.new
checks = 0
check = ->(condition, message) { raise message unless condition; checks += 1 }
capture = ->(&block) do
  [:value, block.call]
rescue => error
  [:error, error.class.name, error.message]
end
if operator == 'is_a?'
  owner = Class.new
  actor = action == 'tree' ? Class.new(owner).new : owner.new
  name = 'rejected'
  array = [actor, target, nil]
else
  owner = Array
  name = operator == 'reject' ? 'rejected' : 'detected'
  array = [nil, target, {}]
end
original = owner.instance_method(operator)
reference = info[:originals].fetch(name).bind(host)
actual = host.method(name)
check.call(actual.call(array) == reference.call(array), 'warmup differs')
before = info[:stats].call
restore = -> do
  owner.define_method(operator, original)
  owner.send(:public, operator)
end
if action == 'callback'
  # Lookup occurs after the original array element was fetched. Mutate dispatch
  # inside that lookup; a cached guard must not authorize the old predicate.
  PredicateFixture.send(:remove_const, :Target)
  calls = 0
  PredicateFixture::Helpers.define_singleton_method(:const_missing) do |_constant|
    calls += 1
    owner.define_method(operator) { |_value| false }
    Object
  end
  expected = capture.call { reference.call(array) }
  restore.call
  calls = 0
  observed = capture.call { actual.call(array) }
  check.call(observed == expected, 'callback dispatch change ignored')
  check.call(calls == array.length, 'constant lookup replayed or omitted')
  PredicateFixture::Helpers.singleton_class.send(:remove_method, :const_missing)
  PredicateFixture.const_set(:Target, target.class)
elsif action == 'inside'
  # The selected builtin iterator is already executing when its method name
  # changes. Finish that body, then resolve the replacement on the next call.
  actor = Object.new
  mutating = false
  actor.define_singleton_method(:is_a?) do |_klass|
    owner.define_method(operator) { |_unused = nil, &_block| :replacement } if mutating
    false
  end
  input = [actor, target]
  expected = reference.call(input)
  mutating = true
  observed = actual.call(input)
  check.call(observed == expected, 'iterator replacement restarted an active body')
  check.call(info[:stats].call[:array_predicates] > before[:array_predicates], "iterator callback did not exercise native body: #{before.inspect}/#{info[:stats].call.inspect}")
  check.call(actual.call(input) == :replacement, 'next call ignored iterator replacement')
else
  case action
  when 'private', 'protected'
    owner.send(action, operator)
  when 'remove'
    if owner == Array
      owner.send(:remove_method, operator)
    else
      owner.define_method(operator) { |_value| false }
      owner.send(:remove_method, operator)
    end
  when 'undef'
    owner.send(:undef_method, operator)
  when 'alias'
    owner.send(:alias_method, operator, operator == 'reject' ? :select : operator == 'detect' ? :reject : :nil?)
  when 'prepend'
    owner.prepend(Module.new { define_method(operator) { |_value = nil, &_block| :override } })
  when 'replace', 'tree', 'restore'
    owner.define_method(operator) { |_value = nil, &_block| operator == 'is_a?' ? false : :override }
  else raise 'unknown action'
  end
  expected = capture.call { reference.call(array) }
  observed = capture.call { actual.call(array) }
  # Restore Array methods before test infrastructure itself iterates arrays.
  restore.call unless action == 'prepend'
  check.call(observed == expected, "mutation differs: #{operator}/#{action}")
  if action == 'restore'
    check.call(capture.call { actual.call(array) } == capture.call { reference.call(array) }, 'restored method differs')
  end
end
restore.call unless action == 'prepend'
stats = info[:stats].call
if operator != 'is_a?' && action != 'inside'
  check.call(stats[:array_predicates] == before[:array_predicates], 'changed iterator entered native body') unless action == 'restore'
end
check.call(stats[:active_frames] == 0, 'leaked frame')
puts JSON.generate(checks: checks, stats: stats)
