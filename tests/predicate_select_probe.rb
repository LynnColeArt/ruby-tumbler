# frozen_string_literal: true
# Ordinary CRuby diagnostic only: no Tumbler code is loaded.
require 'json'
require_relative 'predicate_fixture'
host = PredicateFixture::Host.new
100.times { host.send(:selected, [nil]) }
item = Object.new
array = [item]
item.define_singleton_method(:is_a?) { |target| array[0] = :replacement; true }
result = host.send(:selected, array)
puts JSON.generate(ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, warmup: 100,
  kept: result[0].equal?(item) ? 'yielded object' : result[0], source_after: array[0],
  scope: 'Ordinary Ruby mutation diagnostic; no compiler installed; not a timing result.')
