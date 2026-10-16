# frozen_string_literal: true
require 'bundler/setup'
require 'ostruct'
require 'mutex_m'
require 'graphlient'
require 'json'
require 'objspace'
require '/tumbler/compiler/class_loader'
mode, kind = ARGV
source = '/opt/corpus-source/lib/graphlient/query/serializer.rb'
base = ENV.fetch('TUMBLER_GRAPHLIENT_CONSTRUCTOR_BASE', '/tumbler/build/graphlient-constructor')
unit = mode == 'native' ? 'constructor' : mode
info = Tumbler::ClassLoader.install(base + '/' + unit, source: source) if mode != 'ruby'
klass = Graphlient::Query::Serializer
block = proc { nil }
make = case kind
when 'none' then -> { klass.new }
when 'proc' then -> { klass.new(&block) }
when 'literal' then -> { klass.new { nil } }
else raise 'unknown kind'
end
1000.times { make.call }
GC.start
GC.disable
counts = ObjectSpace.count_objects
imemos = ObjectSpace.count_imemo_objects
before = GC.stat(:total_allocated_objects)
1000.times { make.call }
allocations = GC.stat(:total_allocated_objects) - before
final = ObjectSpace.count_objects
imemos_after = ObjectSpace.count_imemo_objects
GC.enable
raise 'native not exercised' if info && info[:stats].call[:root_entries] != 2000
puts JSON.generate(mode: mode, kind: kind, iterations: 1000, allocations: allocations,
  per_call: allocations / 1000.0, stats: info && info[:stats].call, object_deltas: final.to_h { |key, value| [key, value - counts.fetch(key, 0)] },
  imemo_deltas: imemos_after.to_h { |key, value| [key, value - imemos.fetch(key, 0)] },
  scope: 'Allocation diagnosis only; GC disabled in measured component. No CPU or process-memory claim.')
