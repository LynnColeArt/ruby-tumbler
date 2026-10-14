# frozen_string_literal: true
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'
directory, operator = ARGV
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('predicate_fixture.rb', __dir__))
name = operator == 'reject' ? 'rejected' : 'detected'
host = PredicateFixture::Host.new
original = Array.instance_method(operator)
each = Array.instance_method(:each)
target = PredicateFixture::Target.new
calls = 0
begin
  Array.send(:remove_method, operator)
  Array.define_method(:each) { |&block| calls += 1; block.call(target); self }
  expected = info[:originals].fetch(name).bind_call(host, [nil])
  reference_calls = calls
  calls = 0
  actual = host.send(name, [nil])
  native_calls = calls
ensure
  Array.define_method(operator, original)
  Array.define_method(:each, each)
end
matches = actual == expected && reference_calls == native_calls
puts JSON.generate(checks: 2, matches: matches, expected: operator == 'reject' ? expected : expected.equal?(target),
  actual: operator == 'reject' ? actual : actual.equal?(target), reference_each_calls: reference_calls,
  compiled_each_calls: native_calls, stats: info[:stats].call)
