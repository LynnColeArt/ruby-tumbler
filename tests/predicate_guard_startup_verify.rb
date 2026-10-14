# frozen_string_literal: true
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'
directory, action = ARGV
original = Array.instance_method(:reject)
case action
when 'remove' then Array.send(:remove_method, :reject)
when 'replace' then Array.define_method(:reject) { |&_block| :replaced }
when 'private' then Array.send(:private, :reject)
when 'refinement'
  refinements = Module.new { refine(Array) { def reject; :refined; end } }
else raise 'unknown action'
end
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('predicate_fixture.rb', __dir__))
host = PredicateFixture::Host.new
array = [nil, PredicateFixture::Target.new]
capture = ->(&block) { [:value, block.call] rescue [:error, $!.class.name, $!.message] }
expected = capture.call { info[:originals].fetch('rejected').bind_call(host, array) }
actual = capture.call { host.send(:rejected, array) }
stats = info[:stats].call
Array.send(:public, :reject) if action == 'private'
if action == 'private'
  raise 'visibility was cached at startup' unless host.send(:rejected, array) == [nil]
end
Array.define_method(:reject, original)
raise 'startup mutation differs' unless actual == expected
raise 'unproven startup body executed natively' unless stats[:array_predicates] == 0
raise 'lost refinement fixture' if action == 'refinement' && !refinements
puts JSON.generate(checks: action == 'private' ? 3 : 2, stats: info[:stats].call)
