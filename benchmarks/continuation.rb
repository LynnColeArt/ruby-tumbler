# frozen_string_literal: true
require 'json'
require_relative '../tests/continuation_fixture'
require_relative '../compiler/class_loader'
base, mode, scenario = ARGV
count, iterations = case scenario
when 'short' then [16, 1_000_000]
when 'long' then [256, 250_000]
else raise 'unknown workload'
end
Tumbler::ClassLoader.install("#{base}/#{mode}", source: File.expand_path('../tests/continuation_fixture.rb', __dir__)) unless mode == 'ruby'
operation = ContinuationFixture.new.method(:graph)
callback = -> { 7 }
2000.times { raise 'warmup mismatch' unless operation.call(callback, count) == 7 + count }
GC.start
allocations = GC.stat(:total_allocated_objects)
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC)
result = nil
iterations.times { result = operation.call(callback, count) }
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall
spent = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
allocated = GC.stat(:total_allocated_objects) - allocations
raise 'result mismatch' unless result == 7 + count
GC.start
status = File.read('/proc/self/status')
puts JSON.generate(runtime: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, mode: mode, scenario: scenario,
                   iterations: iterations, loop_count: count, warmup: 2000, result: result,
                   cpu_seconds: spent, wall_seconds: elapsed, allocated_objects: allocated,
                   rss_kib: status[/^VmRSS:\s+(\d+)/, 1].to_i, peak_rss_kib: status[/^VmHWM:\s+(\d+)/, 1].to_i,
                   affinity: status[/^Cpus_allowed_list:\s+(.*)/, 1],
                   stats: mode == 'ruby' ? {} : TumblerClassNative.stats)
