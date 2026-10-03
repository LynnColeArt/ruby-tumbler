# frozen_string_literal: true
require 'json'
directory, probe = ARGV
original_module = Module.new { module_eval(File.read(JSON.parse(File.read(File.join(directory, 'manifest.json'))).fetch('source'))) }
original = Object.new.extend(original_module)
if probe == 'hook'
  module TumblerNative
    def self.singleton_method_added(name)
      return unless name == :typed_step && !@changing
      @changing = true
      define_singleton_method(:typed_step) { |value| 777 }
      @changing = false
    end
  end
  original.define_singleton_method(:typed_step) { |value| 777 }
end
require File.join(directory, 'tumbler_native.so')
receivers = [original, TumblerNative]
case probe
when 'replace'
  receivers.each { |receiver| receiver.define_singleton_method(:typed_step) { |value| 777 } }
when 'transitive'
  receivers.each { |receiver| receiver.define_singleton_method(:typed_negative) { |value| true } }
when 'private', 'protected'
  receivers.each { |receiver| receiver.singleton_class.send(probe.to_sym, :typed_step) }
when 'remove', 'undef'
  receivers.each do |receiver|
    owner = probe == 'remove' && receiver.equal?(original) ? original_module : receiver.singleton_class
    owner.send(probe == 'remove' ? :remove_method : :undef_method, :typed_step)
    receiver.define_singleton_method(:method_missing) { |name, *args| name == :typed_step ? 777 : super(name, *args) }
  end
when 'prepend'
  receivers.each do |receiver|
    receiver.singleton_class.prepend(Module.new do
      def typed_step(value)
        super + 2
      end
    end)
  end
when 'plus', 'less'
  owner, method = Integer, probe == 'plus' ? :+ : :<
  saved = owner.instance_method(method)
  log = []
  owner.define_method(method) { |other| log << [self, other]; saved.bind_call(self, other) }
when 'plus_private', 'plus_protected'
  Integer.class_eval { send(probe == 'plus_private' ? :private : :protected, :+) }
when 'between_calls'
  factory = lambda do |receiver|
    value, events = Object.new, []
    value.define_singleton_method(:*) do |other|
      events << :multiply
      receiver.define_singleton_method(:typed_step) { |x| events << :replacement; 777 }
      GC.start
      GC.compact
      3
    end
    [value, events]
  end
  args = receivers.map { |receiver| factory.call(receiver) }
  results = receivers.zip(args).map { |receiver, input| receiver.typed_chain(input[0]) }
  raise "replayed effects or skipped later dispatch: #{[results, args.map { |a| a[1] }].inspect}" unless results[0] == results[1] && args[0][1] == args[1][1] && args[1][1] == [:multiply, :replacement]
end
outcome = lambda do |receiver, name, *args|
  receiver.public_send(name, *args)
rescue NoMethodError => error
  [error.class, error.name, error.args]
end
checks = 0
unless probe == 'between_calls'
  %i[typed_chain typed_branch typed_boolean typed_polymorphic typed_argument_order typed_deep typed_branch_outer].each do |name|
    log&.clear
    expected = outcome.call(original, name, -3)
    expected_log = log&.dup
    log&.clear
    actual = outcome.call(TumblerNative, name, -3)
    raise "different #{probe}/#{name}" unless expected == actual && expected_log == log
    checks = checks.succ
  end
end
GC.verify_compaction_references(double_heap: true, toward: :empty)
raise 'method entry lost after compaction' unless outcome.call(original, :typed_chain, 3) == outcome.call(TumblerNative, :typed_chain, 3)
puts JSON.generate({ probe: probe, passed: true, checks: checks.succ })
