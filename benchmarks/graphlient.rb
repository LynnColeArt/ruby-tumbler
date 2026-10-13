# frozen_string_literal: true
require 'bundler/setup'
require 'ostruct'
require 'mutex_m'
require 'graphlient'
require 'json'
require '/tumbler/compiler/class_loader'

mode, workload, iterations, warmup = ARGV
iterations = Integer(iterations)
warmup = Integer(warmup || 2_000)
affinity = File.read('/proc/self/status')[/^Cpus_allowed_list:\s*(.+)$/, 1]
raise 'unexpected CPU affinity' unless affinity == '4'
make = if workload == 'small'
  -> { Graphlient::Query.new { query { invoice(id: 10) { line_items } } }.to_s }
else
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
end
expected = make.call
if mode != 'ruby'
  Tumbler::ClassLoader.install('/tumbler/build/graphlient/' + mode,
    source: '/opt/corpus-source/lib/graphlient/query/serializer.rb')
end
warmup.times { raise 'warmup mismatch' unless make.call == expected }
GC.start
read_memory = -> { File.read('/proc/self/status').lines.grep(/\AVm(?:RSS|HWM):/).to_h { |line| [line.split(':').first, line.split[1].to_i * 1024] } }
memory_before = read_memory.call
start_gc = GC.stat
cpu_start = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
wall_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
iterations.times { raise 'timed output mismatch' unless make.call == expected }
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall_start
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu_start
finish_gc = GC.stat
stats = mode == 'ruby' ? nil : TumblerClassNative.stats
raise 'repeat region never ran' if mode == 'repeat' && stats[:literal_repeats] == 0
raise 'control unexpectedly repeated' if stats && mode != 'repeat' && stats[:literal_repeats] != 0
puts JSON.generate(mode: mode, workload: workload, iterations: iterations,
  warmup: warmup, affinity: affinity,
  ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, expected_bytes: expected.bytesize,
  cpu_seconds: cpu, wall_seconds: wall,
  allocations: finish_gc[:total_allocated_objects] - start_gc[:total_allocated_objects],
  collections: finish_gc[:count] - start_gc[:count], memory_before: memory_before,
  memory_after: read_memory.call, stats: stats,
  scope: 'Complete Graphlient query construction and to_s; all timed output bytes compared with original Ruby. No HTTP/GraphQL network execution. Tracing disabled.')
