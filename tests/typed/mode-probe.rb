# frozen_string_literal: true
require 'json'
directory, mode = ARGV
manifest = JSON.parse(File.read(File.join(directory, 'manifest.json')))
original = Object.new.extend(Module.new { module_eval(File.read(manifest.fetch('source'))) })
require File.join(directory, 'tumbler_native.so')
checks = 0
outcome = lambda do |receiver, name, *args|
  receiver.public_send(name, *args)
rescue NoMethodError => error
  [error.class, error.name, error.args]
rescue StandardError => error
  [error.class, error.message]
end
values = [-2**100, -2**62, -1, 0, 1, 2**62 - 1, 2**100, nil, false, 1.5, 'x']
random = Random.new(987)
values += Array.new(100) { random.rand(-1_000_000..1_000_000) }
values.each do |value|
  %i[typed_chain typed_branch typed_polymorphic].each do |name|
    raise "different #{mode}/#{name}/#{value.inspect}" unless outcome.call(original, name, value) == outcome.call(TumblerNative, name, value)
    checks += 1
  end
end
[-1, 0, 1, 32, 511, 512, 1023, 1024, 1025].each do |count|
  raise "different #{mode}/fold/#{count}" unless outcome.call(original, :typed_fold, 7, count) == outcome.call(TumblerNative, :typed_fold, 7, count)
  checks += 1
end
GC.verify_compaction_references(double_heap: true, toward: :empty)
raise 'generic control unexpectedly specializes' if mode == 'generic' && !manifest.fetch('typed_call_paths').empty?
raise 'noinline control incorrect' if mode == 'noinline' && !manifest.fetch('typed_call_paths').all? { |plan| plan.fetch('inline_disabled') }
puts JSON.generate({ mode: mode, checks: checks, passed: true })
