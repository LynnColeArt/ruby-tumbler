# frozen_string_literal: true

root = File.expand_path('../..', __dir__)
source = File.read(File.join(root, 'experiments/request_kernels.rb')) + "\n" + File.read(File.join(__dir__, 'scalar-fixtures.rb'))
original = Object.new.extend(Module.new { module_eval(source) })
require File.join(root, 'build/native-tests/tumbler_native.so')
probe = ARGV.fetch(0)
name, args = case probe
             when '+', '*', '>', 'string_plus', 'bytesize', 'private_multiply', 'protected_multiply'
               [:response_cost, %w[title body]]
             when '-' then [:scalar_rebind, ['value', 3]]
             when '<' then [:scalar_less, ['value', 4]]
             when '<=' then [:scalar_less_equal, ['value', 4]]
             when '>=' then [:scalar_nested_branch, ['hi', 4]]
             when '==' then [:scalar_alias, ['value']]
             else raise 'unknown dependency probe'
             end
operation = TumblerNative.method(name)
baseline = original.public_send(name, *args)
raise 'bad baseline' unless operation.call(*args) == baseline
10.times { operation.call(*args) }
GC.start
GC.disable
before = GC.stat(:total_allocated_objects)
100.times { operation.call(*args) }
allocations = GC.stat(:total_allocated_objects) - before
GC.enable
raise 'probe started without a working scalar fast path' unless allocations <= 2

case probe
when 'string_plus'
  saved = String.instance_method(:+)
  String.define_method(:+) { |other| saved.bind_call(self, other).concat('!') }
when 'bytesize'
  String.define_method(:bytesize) { 77 }
when 'private_multiply', 'protected_multiply'
  Integer.send(probe == 'private_multiply' ? :private : :protected, :*)
else
  operator = probe.to_sym
  saved = Integer.instance_method(operator)
  add = Integer.instance_method(:+)
  Integer.define_method(operator) do |other|
    result = saved.bind_call(self, other)
    result.is_a?(Integer) ? add.bind_call(result, 1) : !result
  end
end
outcome = lambda do |receiver|
  [:value, receiver.public_send(name, *args)]
rescue NoMethodError => error
  [:error, error.class, error.name, error.args]
rescue StandardError => error
  [:error, error.class, error.message]
end
expected, actual = outcome.call(original), outcome.call(TumblerNative)
raise "mutation did not change #{name}" if expected == [:value, baseline]
raise "unguarded #{probe}: #{expected.inspect} vs #{actual.inspect}" unless expected == actual
puts "PASS: isolated #{probe}"
