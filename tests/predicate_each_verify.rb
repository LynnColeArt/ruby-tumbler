# frozen_string_literal: true
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'
directory, action = ARGV
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('predicate_fixture.rb', __dir__))
host = PredicateFixture::Host.new
original = Array.instance_method(:each)
reference = info[:originals].fetch('detected').bind(host)
method = host.method(:detected)
before = info[:stats].call
case action
when 'replace' then Array.define_method(:each) { |&_block| :each_override }
when 'private', 'protected' then Array.send(action, :each)
when 'undef' then Array.send(:undef_method, :each)
when 'remove' then Array.send(:remove_method, :each)
else raise 'unknown action'
end
target = PredicateFixture::Target.new
expected = reference.call([target, nil])
actual = method.call([target, nil])
after = info[:stats].call
Array.define_method(:each, original)
Array.send(:public, :each)
raise 'detect depended on each behavior' unless actual.equal?(expected) && actual.equal?(target)
manifest = JSON.parse(File.read(File.join(directory, 'manifest.json')))
minimal = !manifest.fetch('predicate_guards').fetch('each_guard')
should_enter = minimal || %w[private protected].include?(action)
raise 'unexpected each dependency' unless (after[:array_predicates] > before[:array_predicates]) == should_enter
puts JSON.generate(checks: 2, stats: after)
