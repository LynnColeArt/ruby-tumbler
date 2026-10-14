# frozen_string_literal: true
# Diagnostic for a known experimental tracing boundary, separate from checks
# that compare predicate c_call events. No timing conclusions follow.
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'
info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: File.expand_path('predicate_fixture.rb', __dir__))
host = PredicateFixture::Host.new
target = PredicateFixture::Target
run = ->(method) do
  PredicateFixture.send(:remove_const, :Target)
  events = []
  trace = TracePoint.new(:c_call, :c_return) do |event|
    events << [event.event, event.method_id] if %i[reject is_a?].include?(event.method_id)
  end
  PredicateFixture::Helpers.define_singleton_method(:const_missing) { |name| trace.enable; target }
  result = method.call([nil])
  trace.disable
  PredicateFixture::Helpers.singleton_class.send(:remove_method, :const_missing)
  PredicateFixture.const_set(:Target, target)
  [result, events]
end
actual = run.call(host.method(:rejected))
expected = run.call(info[:originals].fetch('rejected').bind(host))
raise 'diagnostic did not use optimized loop' unless info[:stats].call[:array_predicates] == 1
raise 'predicate result changed' unless actual[0] == expected[0]
puts JSON.generate(native: actual, ruby: expected, stats: info[:stats].call,
  scope: 'Mid-call tracing preserves predicate events but cannot reconstruct an erased Array#reject c_return frame. Experimental optimization remains opt-in.')
