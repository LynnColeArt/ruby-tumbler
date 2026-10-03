# frozen_string_literal: true

require 'json'
require 'objspace'
require 'time'
require 'etc'
gem 'rack', '3.2.7'
require 'rack'
require_relative '../experiments/rack_fixture'
implementation, scenario = ARGV.fetch(1), ARGV.fetch(2)
fusion_comparison = ARGV[4] == 'call_fusion'
directory = ARGV.fetch(0)
directory = File.join(directory, %w[native_calls native_graph].include?(implementation) ? 'fused' : 'generic') if fusion_comparison
require File.expand_path('tumbler_native.so', directory)
iterations = Integer(ARGV.fetch(3, '50000'))
profile_iterations = 1000
size = scenario.split('_').last
title, text = size == 'small' ? %w[pre payload] : ['p' * 128, 'v' * 1024]
graph = %w[ruby_graph native_graph native_generic_graph].include?(implementation)
calls = graph || %w[ruby_calls native_calls native_generic_calls].include?(implementation)
native = %w[native native_calls native_generic_calls native_graph native_generic_graph].include?(implementation)
app = TumblerRack::App.new(native ? TumblerNative : TumblerRack.original_kernels(calls: calls),
                          manual: implementation == 'manual', calls: calls && !graph, graph: graph)
base_env = { 'SCRIPT_NAME' => '', 'PATH_INFO' => '/page', 'QUERY_STRING' => '',
             'SERVER_NAME' => 'example.test', 'SERVER_PORT' => '80', 'SERVER_PROTOCOL' => 'HTTP/1.1',
             'rack.url_scheme' => 'http', 'rack.errors' => $stderr }
page_length = title.bytesize + text.bytesize + 16
budget = page_length * 2
cost = budget > 4096 ? budget + 128 : budget + 32
get_token = 200 + page_length + cost + page_length
head_token = 200 + page_length + cost
expected_checksum = if scenario.start_with?('mixed_')
                      get_token * ((iterations + 1) / 2) + head_token * (iterations / 2)
                    else
                      (scenario.start_with?('head_') ? head_token : get_token) * iterations
                    end

operation = lambda do |index|
  method = if scenario.start_with?('mixed_')
             index.even? ? 'GET' : 'HEAD'
           else
             scenario.start_with?('head_') ? 'HEAD' : 'GET'
           end
  # Fresh request hash and String wrappers, not the warmed shared input objects
  # used by the construction-only benchmarks. dup may share backing storage.
  env = base_env.dup
  env['REQUEST_METHOD'] = method
  env['tumbler.title_html'] = title.dup
  env['tumbler.text_html'] = text.dup
  body = nil
  status, headers, body = app.call(env)
  bytes = 0
  body.each { |chunk| bytes += chunk.bytesize }
  status + Integer(headers.fetch('content-length')) + Integer(headers.fetch('x-render-cost')) + bytes
ensure
  body.close if body
end
abort 'unexpected response' unless operation.call(0) == (scenario.start_with?('head_') ? head_token : get_token)

def memory
  status = File.read('/proc/self/status')
  { rss_bytes: status[/^VmRSS:\s+(\d+)\s+kB$/, 1].to_i * 1024,
    peak_rss_bytes: status[/^VmHWM:\s+(\d+)\s+kB$/, 1].to_i * 1024 }
end

1000.times { |i| operation.call(i) }
latencies = Array.new(iterations)
GC.measure_total_time = true
GC.start
rss_before = memory
stats_before = GC.stat
gc_before = GC.total_time
cpu_before = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond)
wall_before = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
checksum = 0
iterations.times do |i|
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
  checksum += operation.call(i)
  latencies[i] = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - start
end
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - wall_before
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond) - cpu_before
gc_time = GC.total_time - gc_before
stats_after = GC.stat
rss_after = memory
abort 'checksum changed' unless checksum == expected_checksum
GC.start
rss_after_gc = memory
latencies.sort!
percentile = ->(fraction) { latencies[(fraction * latencies.length).ceil - 1] }

# Profile the whole request operation separately, including fresh inputs,
# routing, header conversions, body objects, enumeration, and close.
GC.start
ObjectSpace.trace_object_allocations_clear
GC.disable
generation = GC.count
ObjectSpace.trace_object_allocations_start
profile_iterations.times { |i| operation.call(i) }
ObjectSpace.trace_object_allocations_stop
string_count, string_storage = 0, 0
ObjectSpace.each_object(String) do |string|
  next unless ObjectSpace.allocation_generation(string) == generation
  string_count += 1
  string_storage += ObjectSpace.memsize_of(string)
end
GC.enable
ObjectSpace.trace_object_allocations_clear
GC.start
puts JSON.generate({
  schema_version: 1, recorded_at: Time.now.utc.iso8601,
  implementation: implementation, scenario: scenario, workload: fusion_comparison ? 'rack_call_fusion' : 'rack_request',
  runtime: RUBY_DESCRIPTION, rack: Gem.loaded_specs.fetch('rack').version.to_s,
  yjit_enabled: RubyVM::YJIT.enabled?, zjit_enabled: RubyVM::ZJIT.enabled?,
  environment: { kernel: Etc.uname, cpu_model: File.read('/proc/cpuinfo')[/^model name\s*:\s*(.+)$/, 1] },
  configuration: { response_graph: graph, iterations: iterations, warmup: 1000, profile_iterations: profile_iterations,
                   concurrency: 1, transport: 'in_process', fresh_input_wrappers: true,
                   input_bytes: [title.bytesize, text.bytesize], output_bytes: page_length,
                   checksum_per_get: get_token, checksum_per_head: head_token,
                   latency_timing: 'every request; includes input preparation and response consumption',
                   compiler_manifest: JSON.parse(File.read(File.join(directory, 'manifest.json'))) },
  checksum: checksum,
  metrics: { wall_ns: wall, cpu_ns: cpu, gc_time_ns: gc_time,
             gc_count: stats_after[:count] - stats_before[:count],
             allocated_objects: stats_after[:total_allocated_objects] - stats_before[:total_allocated_objects],
             profiled_string_objects: string_count, profiled_string_storage_bytes: string_storage,
             latency_p50_ns: percentile.call(0.50), latency_p95_ns: percentile.call(0.95), latency_p99_ns: percentile.call(0.99),
             rss_before_bytes: rss_before[:rss_bytes], rss_after_bytes: rss_after[:rss_bytes],
             peak_rss_bytes: rss_after[:peak_rss_bytes], rss_after_gc_bytes: rss_after_gc[:rss_bytes] }
})
