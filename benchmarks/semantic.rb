# frozen_string_literal: true
require 'json'
require_relative '../tests/semantic_fixture'
require_relative '../compiler/class_loader'
base, mode = ARGV
Tumbler::ClassLoader.install("#{base}/#{mode}", source: File.expand_path('../tests/semantic_fixture.rb', __dir__)) unless mode == 'ruby'
operation = SemanticFixture.new.method(:fold)
2000.times { raise 'warmup mismatch' unless operation.call(7, 64) == 71 }
GC.start
allocations = GC.stat(:total_allocated_objects)
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC)
result = nil
1_000_000.times { result = operation.call(7, 64) }
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall
spent = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
allocated = GC.stat(:total_allocated_objects) - allocations
raise 'result mismatch' unless result == 71
GC.start
status = File.read('/proc/self/status')
puts JSON.generate(runtime: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, mode: mode,
                   iterations: 1_000_000, loop_count: 64, warmup: 2000, result: result,
                   cpu_seconds: spent, wall_seconds: elapsed, allocated_objects: allocated,
                   rss_kib: status[/^VmRSS:\s+(\d+)/, 1].to_i, peak_rss_kib: status[/^VmHWM:\s+(\d+)/, 1].to_i,
                   affinity: status[/^Cpus_allowed_list:\s+(.*)/, 1],
                   stats: mode == 'ruby' ? {} : TumblerClassNative.stats)
