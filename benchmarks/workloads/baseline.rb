# frozen_string_literal: true

require "json"

case_name, iterations_text, warmup_text = ARGV
iterations = Integer(iterations_text || "20000", 10)
warmup = Integer(warmup_text || "1000", 10)
abort "iterations must be positive; warmup must be nonnegative" unless iterations.positive? && warmup >= 0

record = { id: 42, name: "Tumbler", active: true, tags: ["ruby", "rails", "native"] }
numbers = (1..64).to_a
accessor_type = Class.new
accessor_type.class_eval("def value; @value; end\ndef value=(value); @value = value; end", __FILE__, __LINE__)
accessor = accessor_type.new

workload = case case_name
when "serialization"
  ->(count) { total = 0; count.times { total += JSON.generate(record).bytesize }; total }
when "array_pipeline"
  ->(count) { total = 0; count.times { total += numbers.select(&:even?).map { |n| n * 3 }.sum }; total }
when "generated_accessor"
  ->(count) { total = 0; count.times { |n| accessor.value = n; total += accessor.value }; total }
else
  abort "unknown workload: #{case_name.inspect}"
end

def resident_memory
  return { rss_bytes: nil, peak_rss_bytes: nil } unless File.readable?("/proc/self/status")

  status = File.read("/proc/self/status")
  rss = status[/^VmRSS:\s+(\d+)\s+kB$/, 1]
  peak = status[/^VmHWM:\s+(\d+)\s+kB$/, 1]
  { rss_bytes: rss && rss.to_i * 1024, peak_rss_bytes: peak && peak.to_i * 1024 }
end

workload.call(warmup)
GC.measure_total_time = true if GC.respond_to?(:measure_total_time=)
GC.start
memory_before = resident_memory
stats_before = GC.stat
gc_time_before = GC.respond_to?(:total_time) ? GC.total_time : nil
cpu_before = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond)
wall_before = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
checksum = workload.call(iterations)
wall_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - wall_before
cpu_ns = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond) - cpu_before
gc_time_after = GC.respond_to?(:total_time) ? GC.total_time : nil
stats_after = GC.stat
memory_after = resident_memory

puts JSON.generate({
  schema_version: 1,
  case: case_name,
  iterations: iterations,
  warmup: warmup,
  checksum: checksum,
  runtime: {
    description: RUBY_DESCRIPTION,
    platform: RUBY_PLATFORM,
    yjit_enabled: defined?(RubyVM::YJIT) ? RubyVM::YJIT.enabled? : false,
    zjit_enabled: defined?(RubyVM::ZJIT) ? RubyVM::ZJIT.enabled? : false
  },
  metrics: {
    wall_ns: wall_ns,
    cpu_ns: cpu_ns,
    allocated_objects: stats_after[:total_allocated_objects] - stats_before[:total_allocated_objects],
    gc_count: stats_after[:count] - stats_before[:count],
    gc_time_ns: gc_time_before && gc_time_after ? gc_time_after - gc_time_before : nil,
    rss_before_bytes: memory_before[:rss_bytes],
    rss_after_bytes: memory_after[:rss_bytes],
    peak_rss_bytes: memory_after[:peak_rss_bytes],
    heap_live_slots_after: stats_after[:heap_live_slots]
  }
})
