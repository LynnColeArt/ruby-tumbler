# frozen_string_literal: true
require 'json'
require 'digest'
require_relative '../tests/materialized_continuation_fixture'
require_relative '../compiler/class_loader'
base, mode, scenario = ARGV
size, iterations = case scenario
when 'small' then [8, 500_000]
when 'large' then [8192, 100_000]
when 'snapshot' then [8192, 100_000]
else raise 'unknown workload'
end
Tumbler::ClassLoader.install("#{base}/#{mode}", source: File.expand_path('../tests/materialized_continuation_fixture.rb', __dir__)) unless mode == 'ruby'
operation = MaterializedContinuationFixture.new.method(scenario == 'snapshot' ? :snapshot_page : :page)
callback = ->(_) {}
left, right = 'x' * size, 'y' * size
expected = '[' + left + '](' + right + ')'
2000.times { raise 'warmup mismatch' unless operation.call(callback, left, right) == expected }
GC.start
allocations = GC.stat(:total_allocated_objects)
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC)
result = nil
iterations.times { result = operation.call(callback, left, right) }
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall
spent = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
allocated = GC.stat(:total_allocated_objects) - allocations
raise 'result mismatch' unless result == expected
GC.start
status = File.read('/proc/self/status')
puts JSON.generate(runtime: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, mode: mode, scenario: scenario,
                   input_bytes_each: size, iterations: iterations, warmup: 2000, result_bytes: result.bytesize,
                   result_sha256: Digest::SHA256.hexdigest(result),
                   cpu_seconds: spent, wall_seconds: elapsed, allocated_objects: allocated,
                   rss_kib: status[/^VmRSS:\s+(\d+)/, 1].to_i, peak_rss_kib: status[/^VmHWM:\s+(\d+)/, 1].to_i,
                   affinity: status[/^Cpus_allowed_list:\s+(.*)/, 1],
                   stats: mode == 'ruby' ? {} : TumblerClassNative.stats)
