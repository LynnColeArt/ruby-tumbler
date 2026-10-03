# frozen_string_literal: true

require "json"
require "objspace"
require "time"
require "etc"
workload = ARGV.fetch(4)
abort "unknown workload" unless %w[strings rendering materialization bytesize literal_guards].include?(workload)
if workload == 'literal_guards'
  require_relative '../experiments/request_kernels'
elsif %w[materialization bytesize].include?(workload)
  require_relative "../experiments/#{workload}"
else
  require_relative "../examples/#{workload}"
end
require File.expand_path("tumbler_native.so", ARGV.fetch(0))

implementation = ARGV.fetch(1)
scenario = ARGV.fetch(2)
iterations = Integer(ARGV.fetch(3, "50000"))
profile_iterations = 1000
size = workload == 'literal_guards' ? 'medium' : scenario.delete_prefix("interpolate_").delete_prefix("flat_").delete_prefix("materialize_")
parts = case size
when "small" then ["pre", "payload", "tail"]
when "medium" then ["p" * 128, "v" * 1024, "s" * 64]
when "large" then ["p" * 8192, "v" * 65536, "s" * 64]
else abort "unknown scenario"
end
parts = parts.take(2) if %w[materialization bytesize literal_guards].include?(workload)
length_result = workload == 'literal_guards' || (workload == "bytesize" && !scenario.start_with?("materialize_"))
name = if workload == 'literal_guards'
         scenario == 'cost' ? :response_cost : :response_length
       elsif workload == "bytesize"
         if scenario.start_with?("materialize_") then :bytesize_materialized_page
         elsif scenario.start_with?("flat_") then :flat_bytesize
         else :staged_bytesize end
       elsif workload == "materialization"
         scenario.start_with?("flat_") ? :flat_page : :staged_page
       elsif workload == "strings" then :assemble
       elsif scenario.start_with?("interpolate_") then :interpolate_card
       else :render_card end
operation = implementation == "ruby" ? method(name) : TumblerNative.method(name)
expected = if workload == "strings"
  parts.join
elsif %w[materialization bytesize literal_guards].include?(workload)
  "<h1>#{parts[0]}</h1><p>#{parts[1]}</p>"
else
  '<article class="card"><h2>' + parts[0] + '</h2><div class="body">' + parts[1] + '</div><footer>' + parts[2] + '</footer></article>'
end
numeric_result = expected.bytesize
if workload == 'literal_guards' && scenario == 'cost'
  budget = numeric_result * 2
  numeric_result = budget > 4096 ? budget + 128 : budget + 32
end
abort "unexpected result" unless operation.call(*parts) == (length_result ? numeric_result : expected)

def memory
  status = File.read("/proc/self/status")
  { rss_bytes: status[/^VmRSS:\s+(\d+)\s+kB$/, 1].to_i * 1024,
    peak_rss_bytes: status[/^VmHWM:\s+(\d+)\s+kB$/, 1].to_i * 1024 }
end

1000.times { operation.call(*parts) }
GC.measure_total_time = true
GC.start
rss_before = memory
stats_before = GC.stat
gc_time = GC.total_time
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond)
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
checksum = 0
if length_result
  iterations.times { checksum += operation.call(*parts) }
else
  iterations.times { checksum += operation.call(*parts).bytesize }
end
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - wall
elapsed_cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond) - cpu
elapsed_gc = GC.total_time - gc_time
stats_after = GC.stat
rss_after = memory
abort "checksum changed" unless checksum == numeric_result * iterations
GC.start
rss_after_gc = memory

# Separate diagnostic pass: retain all allocations without GC, then sum String storage.
# This measures object storage and owned buffers, not allocator overhead or all C allocation.
GC.start
ObjectSpace.trace_object_allocations_clear
GC.disable
generation = GC.count
ObjectSpace.trace_object_allocations_start
profile_iterations.times { operation.call(*parts) }
ObjectSpace.trace_object_allocations_stop
string_count = 0
string_bytes = 0
ObjectSpace.each_object(String) do |string|
  next unless ObjectSpace.allocation_generation(string) == generation
  string_count += 1
  string_bytes += ObjectSpace.memsize_of(string)
end
GC.enable
ObjectSpace.trace_object_allocations_clear
GC.start

puts JSON.generate({
  schema_version: 1, recorded_at: Time.now.utc.iso8601,
  implementation: implementation, scenario: scenario, workload: workload, method: name,
  runtime: RUBY_DESCRIPTION, yjit_enabled: RubyVM::YJIT.enabled?, zjit_enabled: RubyVM::ZJIT.enabled?,
  environment: { kernel: Etc.uname, cpu_model: File.read("/proc/cpuinfo")[/^model name\s*:\s*(.+)$/, 1] },
  configuration: { iterations: iterations, warmup: 1000, profile_iterations: profile_iterations,
                   input_bytes: parts.map(&:bytesize), output_bytes: expected.bytesize,
                   result_kind: length_result ? "Integer" : "String",
                   expected_numeric_result: numeric_result,
                   compiler_manifest: JSON.parse(File.read(File.join(ARGV.fetch(0), "manifest.json"))) },
  checksum: checksum,
  metrics: { wall_ns: elapsed, cpu_ns: elapsed_cpu, gc_time_ns: elapsed_gc,
             gc_count: stats_after[:count] - stats_before[:count],
             allocated_objects: stats_after[:total_allocated_objects] - stats_before[:total_allocated_objects],
             profiled_string_objects: string_count, profiled_string_storage_bytes: string_bytes,
             rss_before_bytes: rss_before[:rss_bytes], rss_after_bytes: rss_after[:rss_bytes],
             peak_rss_bytes: rss_after[:peak_rss_bytes], rss_after_gc_bytes: rss_after_gc[:rss_bytes] }
})
