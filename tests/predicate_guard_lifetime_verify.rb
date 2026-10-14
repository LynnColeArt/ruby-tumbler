# frozen_string_literal: true
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'
directory = ARGV.fetch(0)
GC.stress = true if ARGV[1] == 'gc-load'
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('predicate_fixture.rb', __dir__))
GC.stress = false
host = PredicateFixture::Host.new
target = PredicateFixture::Target.new
other = Object.new
values = [other, target, nil]
checks = 0
20.times do
  GC.start
  GC.verify_compaction_references(double_heap: true, toward: :empty)
  rejected = host.send(:rejected, values)
  detected = host.send(:detected, values)
  raise 'body proof lost after collection' unless rejected == [other, nil] && detected.equal?(target)
  checks += 2
end
stats = info[:stats].call
raise 'GC probe did not exercise native bodies' unless stats[:array_predicates] == 40 && stats[:predicate_builtin_items] == 100
checks += 1
puts JSON.generate(checks: checks, stats: stats)
