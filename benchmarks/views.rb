# frozen_string_literal: true
require 'json'
require 'objspace'
require 'time'
require 'etc'
require_relative '../experiments/byte_views'
base, implementation, scenario = ARGV
mode = { 'generic' => 'generic', 'scalar' => 'scalar', 'materialized' => 'materialized', 'native' => 'native', 'aligned' => 'aligned' }.fetch(implementation, 'native')
directory = File.join(base, mode)
require File.expand_path('tumbler_native.so', directory)
case scenario
when 'length_small' then name, bytes, offset, count, iterations = :window_length, 128, 16, 32, 500_000
when 'length_backing' then name, bytes, offset, count, iterations = :window_length, 8 * 1024 * 1024, 16, 32, 500_000
when 'sum_small' then name, bytes, offset, count, iterations = :window_sum, 128, 16, 32, 100_000
when 'sum_medium' then name, bytes, offset, count, iterations = :window_sum, 2048, 32, 1024, 8192
when 'sum_large' then name, bytes, offset, count, iterations = :window_sum, 128 * 1024, 16, 65_536, 256
when 'repeated_medium' then name, bytes, offset, count, iterations = :window_repeated_sum, 2048, 32, 1024, 8192
when 'escape_backing' then name, bytes, offset, count, iterations = :window_copy, 8 * 1024 * 1024, 16, 32, 100_000
when 'escape_large' then name, bytes, offset, count, iterations = :window_copy, 8 * 1024 * 1024, 16, 65_536, 8192
when 'kernel_large' then name, bytes, offset, count, iterations = :window_sum, 128 * 1024, 16, 65_536, 16_384
when 'kernel_repeated' then name, bytes, offset, count, iterations = :window_repeated_sum, 128 * 1024, 16, 65_536, 16_384
else abort 'unknown scenario'
end
pattern = (0..255).to_a.pack('C*')
input = (pattern * ((bytes + 255) / 256)).byteslice(0, bytes)
arguments = [input, offset, count]
expected = case name
           when :window_length then count
           when :window_copy then input.byteslice(offset, count).bytesize
           else input.byteslice(offset, count).sum(0) * (name == :window_repeated_sum ? 2 : 1)
           end
operation = if implementation == 'manual'
              lambda do |source, start, length|
                result = source.byteslice(start, length)
                case name
                when :window_length then result.bytesize
                when :window_copy then result
                else result.sum(0) * (name == :window_repeated_sum ? 2 : 1)
                end
              end
            elsif implementation == 'ruby' then method(name)
            else TumblerNative.method(name)
            end
consume = name == :window_copy ? ->(result) { result.bytesize } : ->(result) { result }
abort 'wrong result' unless consume.call(operation.call(*arguments)) == expected
warmup = scenario.start_with?('kernel_') ? 100 : 1000
profile_iterations = 1000
warmup.times { operation.call(*arguments) }
def memory
  text = File.read('/proc/self/status')
  { rss: text[/^VmRSS:\s+(\d+)\s+kB$/, 1].to_i * 1024,
    peak: text[/^VmHWM:\s+(\d+)\s+kB$/, 1].to_i * 1024 }
end
GC.measure_total_time = true
GC.start
before_memory, before = memory, GC.stat
gc_before = GC.total_time
cpu_before = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond)
wall_before = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
checksum = 0
iterations.times { checksum += consume.call(operation.call(*arguments)) }
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - wall_before
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond) - cpu_before
gc_time = GC.total_time - gc_before
after, after_memory = GC.stat, memory
abort 'checksum changed' unless checksum == expected * iterations
GC.start
after_gc = memory
GC.start
ObjectSpace.trace_object_allocations_clear
GC.disable
generation = GC.count
ObjectSpace.trace_object_allocations_start
profile_iterations.times { operation.call(*arguments) }
ObjectSpace.trace_object_allocations_stop
strings, storage = 0, 0
ObjectSpace.each_object(String) do |string|
  next unless ObjectSpace.allocation_generation(string) == generation
  strings += 1
  storage += ObjectSpace.memsize_of(string)
end
GC.enable
ObjectSpace.trace_object_allocations_clear
GC.start
puts JSON.generate({ schema_version: 1, recorded_at: Time.now.utc.iso8601,
  implementation: implementation, scenario: scenario, method: name, workload: 'derived_byte_views',
  runtime: RUBY_DESCRIPTION, yjit_enabled: RubyVM::YJIT.enabled?, zjit_enabled: RubyVM::ZJIT.enabled?,
  environment: { kernel: Etc.uname, cpu_model: File.read('/proc/cpuinfo')[/^model name\s*:\s*(.+)$/, 1] },
  configuration: { iterations: iterations, warmup: warmup, profile_iterations: profile_iterations,
    input_bytes: bytes, view_offset: offset, view_bytes: count, expected_result: expected,
    concurrency: 1, reused_inputs: true, transport: 'kernel_call', compiler_manifest: JSON.parse(File.read(File.join(directory, 'manifest.json'))) },
  checksum: checksum, metrics: { wall_ns: wall, cpu_ns: cpu, gc_time_ns: gc_time,
    gc_count: after[:count] - before[:count], allocated_objects: after[:total_allocated_objects] - before[:total_allocated_objects],
    profiled_string_objects: strings, profiled_string_storage_bytes: storage,
    rss_before_bytes: before_memory[:rss], rss_after_bytes: after_memory[:rss], peak_rss_bytes: after_memory[:peak], rss_after_gc_bytes: after_gc[:rss] }
})
