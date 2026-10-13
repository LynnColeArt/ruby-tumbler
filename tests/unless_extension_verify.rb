# frozen_string_literal: true
require 'json'
require_relative 'unless_fixture'
require_relative '../compiler/class_loader'
info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: File.expand_path('unless_fixture.rb', __dir__))
receiver = UnlessHarness.new
checks = 0
values = [nil, false, true, 0, -1, 2**100, '', 'x', [], {}, UnlessBangTrap.new]
%w[choose modifier empty identity_unless effect].each do |method|
  values.each do |value|
    expected = info[:originals].fetch(method).bind_call(receiver, value)
    actual = receiver.public_send(method, value)
    raise "mismatch #{method}: #{value.inspect}" unless expected == actual
    if method == 'identity_unless'
      raise 'identity changed' unless actual.equal?(value)
    end
    checks += 1
  end
end
values.product(values).each do |left, right|
  expected = info[:originals].fetch('nested').bind_call(receiver, left, right)
  raise 'nested mismatch' unless receiver.nested(left, right) == expected
  checks += 1
end
# Real Ruby dispatch in the predicate remains live after native installation.
UnlessHarness.define_method(:checked) { |value| @checks += 2; value }
values.each do |value|
  expected = info[:originals].fetch('effect').bind_call(receiver, value)
  raise 'predicate replacement mismatch' unless receiver.effect(value) == expected
  checks += 1
end
GC.verify_compaction_references(double_heap: true, toward: :empty)
raise 'truthy object incorrectly negated' unless receiver.choose(UnlessBangTrap.new) == 22
puts JSON.generate(checks: checks + 1, ruby: RUBY_DESCRIPTION, stats: TumblerClassNative.stats)
