# frozen_string_literal: true
require 'json'
require 'time'
require 'etc'
require_relative '../experiments/typed_calls'
base, implementation, scenario = ARGV
mode = %w[generic noinline native].include?(implementation) ? implementation : 'native'
directory = File.join(base, mode)
require File.expand_path('tumbler_native.so', directory)
case scenario
when 'chain' then name, args, iterations = :typed_chain, [7], 1_000_000
when 'branch' then name, args, iterations = :typed_branch, [-7], 1_000_000
when 'fold_small' then name, args, iterations = :typed_fold, [7, 32], 20_000
when 'fold_medium' then name, args, iterations = :typed_fold, [7, 512], 4_000
when 'kernel_medium' then name, args, iterations = :typed_fold, [7, 512], 200_000
else abort 'unknown scenario'
end
flat_name = { typed_chain: :flat_chain, typed_branch: :flat_branch, typed_fold: :flat_fold }.fetch(name)
expected = method(name).call(*args)
operation = case implementation
            when 'ruby' then method(name)
            when 'flat_ruby' then method(flat_name)
            when 'flat_native' then TumblerNative.method(flat_name)
            else TumblerNative.method(name)
            end
raise 'wrong initial result' unless operation.call(*args) == expected
1000.times { operation.call(*args) }
def process_memory
  text = File.read('/proc/self/status')
  { rss: text[/^VmRSS:\s+(\d+)\s+kB$/, 1].to_i * 1024,
    peak: text[/^VmHWM:\s+(\d+)\s+kB$/, 1].to_i * 1024 }
end
GC.measure_total_time = true
GC.start
before_memory, before = process_memory, GC.stat
gc_before = GC.total_time
cpu_before = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond)
wall_before = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
checksum = 0
iterations.times { checksum += operation.call(*args) }
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - wall_before
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond) - cpu_before
gc_time = GC.total_time - gc_before
after, after_memory = GC.stat, process_memory
raise 'wrong timed result' unless checksum == expected * iterations
GC.start
after_gc = process_memory
puts JSON.generate({ schema_version: 1, recorded_at: Time.now.utc.iso8601, implementation: implementation,
  scenario: scenario, method: name, workload: 'typed_scalar_calls', runtime: RUBY_DESCRIPTION,
  yjit_enabled: RubyVM::YJIT.enabled?, zjit_enabled: RubyVM::ZJIT.enabled?,
  environment: { kernel: Etc.uname, cpu_model: File.read('/proc/cpuinfo')[/^model name\s*:\s*(.+)$/, 1] },
  configuration: { iterations: iterations, warmup: 1000, arguments: args, expected_result: expected,
    concurrency: 1, reused_inputs: true, transport: 'kernel_call', artifact_bytes: File.size(File.join(directory, 'tumbler_native.so')),
    compiler_manifest: JSON.parse(File.read(File.join(directory, 'manifest.json'))) }, checksum: checksum,
  metrics: { wall_ns: wall, cpu_ns: cpu, gc_time_ns: gc_time, gc_count: after[:count] - before[:count],
    allocated_objects: after[:total_allocated_objects] - before[:total_allocated_objects],
    rss_before_bytes: before_memory[:rss], rss_after_bytes: after_memory[:rss], peak_rss_bytes: after_memory[:peak], rss_after_gc_bytes: after_gc[:rss] } })
