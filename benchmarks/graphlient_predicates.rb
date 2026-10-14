# frozen_string_literal: true
require 'bundler/setup'
require 'ostruct'
require 'mutex_m'
require 'graphlient'
require 'json'
require '/tumbler/compiler/class_loader'

mode, workload, iterations, warmup = ARGV
iterations, warmup = Integer(iterations), Integer(warmup)
affinity = File.read('/proc/self/status')[/^Cpus_allowed_list:\s*(.+)$/, 1]
raise 'unexpected CPU affinity' unless affinity == '4'
make = case workload
when 'small'
  -> { Graphlient::Query.new { query { invoice(id: 10) { line_items } } }.to_s }
when 'nested'
  -> do
    Graphlient::Query.new do
      query(invoice_id: :int) do
        12.times do |i|
          invoice(id: i, threshold: 10.3, item_list: ['str_item', 2]) do
            line_items { line_item_type; fee_in_cents }
          end
        end
      end
    end.to_s
  end
else raise 'unknown workload'
end
expected = make.call
units = {}
if mode != 'ruby'
  units[:indent] = Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_GRAPHLIENT_INDENT', '/tumbler/build/graphlient/repeat'), source: '/opt/corpus-source/lib/graphlient/query/serializer.rb')
  if mode != 'repeat'
    units[:predicates] = Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_GRAPHLIENT_BASE', '/tumbler/build/graphlient-predicates') + '/' + mode, source: '/opt/corpus-source/lib/graphlient/query/serializer/arguments.rb')
  end
end
warmup.times { raise 'warmup mismatch' unless make.call == expected }
GC.start
memory = -> { File.read('/proc/self/status').lines.grep(/\AVm(?:RSS|HWM):/).to_h { |line| [line.split(':').first, line.split[1].to_i * 1024] } }
memory_before = memory.call
before = GC.stat
cpu_start = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
wall_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
iterations.times { raise 'timed output mismatch' unless make.call == expected }
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall_start
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu_start
after = GC.stat
stats = units.to_h { |name, unit| [name, unit[:stats].call] }
calls = (warmup + iterations) * (workload == 'small' ? 6 : 98)
raise 'wrong indent native count' if mode != 'ruby' && stats[:indent][:literal_repeats] != calls
if stats[:predicates]
  helpers = (warmup + iterations) * (workload == 'small' ? 3 : 49) * (mode.start_with?('selective') ? 2 : 3)
  actual = stats[:predicates][:array_predicates] + stats[:predicates][:original_predicate_bodies]
  raise "wrong module helper count: #{actual}/#{helpers}" unless actual == helpers
  raise 'control entered specialized loop' if !%w[native selective selective-prior selective-ids selective-guards selective-minimal selective-composed].include?(mode.delete_suffix('-cache')) && stats[:predicates][:array_predicates] != 0
end
puts JSON.generate(mode: mode, workload: workload, iterations: iterations, warmup: warmup, affinity: affinity,
  ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, expected_bytes: expected.bytesize,
  cpu_seconds: cpu, wall_seconds: wall, allocations: after[:total_allocated_objects] - before[:total_allocated_objects],
  collections: after[:count] - before[:count], memory_before: memory_before, memory_after: memory.call, stats: stats,
  scope: 'Complete unchanged Graphlient query construction and serialization; every timed output compared to original Ruby. No network execution; tracing disabled.')
