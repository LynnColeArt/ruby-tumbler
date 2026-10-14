# frozen_string_literal: true
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'

info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: File.expand_path('predicate_fixture.rb', __dir__))
parent = Class.new { def selected(_args); :parent; end }
klass = Class.new(parent) { include PredicateFixture::Helpers }
host = klass.new
saved = host.method(:selected)
held = nil
argument = Object.new
argument.define_singleton_method(:select) { |&block| held = block; :retained }
run = ->(method) do
  method.call(argument)
  context = held.binding
  [context.receiver.equal?(host), context.local_variable_get(:args).equal?(argument), context.eval('super(args)')]
end
checks = 0
compare = -> do
  expected = run.call(info[:originals].fetch('selected').bind(host))
  actual = run.call(saved)
  raise "binding context mismatch: #{expected.inspect}/#{actual.inspect}" unless actual == expected
  checks += 1
end
GC.disable
compare.call
# Hold the old weak payload explicitly so collection cannot turn an invalid
# ancestry hit into an accidental miss during these mutations.
map = ObjectSpace.each_object(ObjectSpace::WeakMap).find { |candidate| candidate.key?(host) }
payloads = [map[host]]
before = info[:stats].call[:binding_cache_misses]
klass.prepend(PredicateFixture::Helpers)
compare.call
raise 'changed nearest include-class context did not rebind' unless info[:stats].call[:binding_cache_misses] > before
checks += 1
payloads << map[host]
GC.enable
PredicateFixture::Helpers.prepend(Module.new { def selected(_args); :module_prepend; end })
compare.call
host.define_singleton_method(:unrelated) { :value }
compare.call
GC.verify_compaction_references(double_heap: true, toward: :empty)
compare.call
raise 'lost retained payload controls' unless payloads.all?
puts JSON.generate(checks: checks, stats: info[:stats].call)
