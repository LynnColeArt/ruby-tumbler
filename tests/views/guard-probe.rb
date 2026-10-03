# frozen_string_literal: true
directory, probe = ARGV
source = File.join(directory, 'input.rb')
original = Object.new.extend(Module.new { module_eval(File.read(source), source) })
require File.join(directory, 'tumbler_native.so')
input = 'abc'
# Confirm the specialization is active before damaging any basic-method flag.
operation = TumblerNative.method(:window_sum)
args = [input, 0, 3]
10.times { operation.call(*args) }
GC.start
GC.disable
before = GC.stat(:total_allocated_objects)
100.times { operation.call(*args) }
raise 'fast path inactive before mutation' unless GC.stat(:total_allocated_objects) - before <= 2
GC.enable
case probe
when /^slice/ then owner, method = String, :byteslice
when /^size/ then owner, method = String, :bytesize
when /^byte/, 'mutation_loop' then owner, method = String, :getbyte
when /^plus/ then owner, method = Integer, :+
when /^less/ then owner, method = Integer, :<
end
saved = owner.instance_method(method)
log = []
if probe.end_with?('_private', '_protected')
  owner.class_eval { send(probe.end_with?('_private') ? :private : :protected, method) }
else
  case probe
  when 'slice' then owner.define_method(method) { |offset, count| 'replacement' }
  when 'size' then owner.define_method(method) { 2 }
  when 'byte' then owner.define_method(method) { |index| saved.bind_call(self, index) + 1 }
  when 'plus' then owner.define_method(method) { |other| log << [self, other]; saved.bind_call(self, other) }
  when 'less' then owner.define_method(method) { |other| log << [self, other]; saved.bind_call(self, other) }
  when 'mutation_loop'
    owner.define_method(method) do |index|
      replace('XYZ') if index == 1
      GC.start
      GC.compact
      saved.bind_call(self, index)
    end
  end
end
outcome = lambda do |receiver, name|
  receiver.public_send(name, +'abc', 0, 3)
rescue NoMethodError => error
  [error.class, error.name, error.args]
end
%i[window_sum window_repeated_sum window_length window_alias].each do |name|
  log.clear
  expected = outcome.call(original, name)
  expected_log = log.dup
  log.clear
  actual = outcome.call(TumblerNative, name)
  raise "different #{probe}/#{name}" unless expected == actual && expected_log == log
end
GC.verify_compaction_references(double_heap: true, toward: :empty)
puts "PASS: #{probe}"
