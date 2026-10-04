# frozen_string_literal: true
require 'json'
require_relative '../compiler/class_methods'
require_relative '../compiler/class_loader'
class MaterializedUnionFixture
  def combine(callback, left, right)
    callback.call()
    first = left + right
    first + right
  end
end
directory = File.expand_path('../build/materialized-continuation/union-regression', __dir__)
Tumbler::ClassBuild.new.compile(__FILE__, directory)
info = Tumbler::ClassLoader.install(directory, source: __FILE__)
receiver = MaterializedUnionFixture.new
original = info[:originals].fetch('combine')
checks = 0
assert = ->(condition, label) { raise label unless condition; checks += 1 }
[[7, 3], [2**100, 3], [1.5, 2.5], ['x', 'y'], ['', 'é']].each do |left, right|
  calls = 0
  callback = -> { calls += 1 }
  expected = original.bind_call(receiver, callback, left, right)
  before = TumblerClassNative.stats
  actual = receiver.combine(callback, left, right)
  assert.call(actual == expected && actual.class == expected.class && calls == 2, 'dynamic result type/prefix once')
  if left.is_a?(String)
    assert.call(TumblerClassNative.stats[:continuation_materialized] - before[:continuation_materialized] == 1, 'String candidate succeeds')
  elsif left == 7
    assert.call(TumblerClassNative.stats[:continuation_typed] + TumblerClassNative.stats[:continuation_integer] > before[:continuation_typed] + before[:continuation_integer], 'Integer candidate remains available')
  else
    assert.call(TumblerClassNative.stats[:continuation_fallbacks] - before[:continuation_fallbacks] == 1, 'unsupported primitive type falls back')
  end
end
plan = info[:manifest].fetch('semantic_pipeline').fetch('continuations').first
assert.call(plan.fetch('integer') && plan.fetch('materialized_string'), 'both guarded representation candidates reported')
assert.call(TumblerClassNative.stats[:active_frames] == 0, 'all frames cleaned')
puts JSON.generate(checks: checks, runtime: RUBY_DESCRIPTION, stats: TumblerClassNative.stats)
