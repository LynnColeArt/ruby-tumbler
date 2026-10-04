# frozen_string_literal: true
require 'json'
require 'digest'
require_relative '../tests/string_sink_fixture'
require_relative '../compiler/class_loader'
base, mode, scenario = ARGV
size, iterations = scenario == 'small' ? [8, 500_000] : [8192, 100_000]
Tumbler::ClassLoader.install("#{base}/#{mode}", source: File.expand_path('../tests/string_sink_fixture.rb', __dir__)) unless %w[ruby pieces].include?(mode)
operation = StringSinkFixture.new.method(scenario == 'snapshot' ? :snapshot : :row)
if mode == 'pieces'
  operation = if scenario == 'snapshot'
    ->(callback, output, left, right) do
      saved = "[#{left}]"
      callback.call(output, left)
      output << saved << '(' << right << ')'
    end
  else
    ->(callback, output, left, right) do
      callback.call(output, left)
      output << '[' << left << '](' << right << ')'
    end
  end
end
callback = ->(_, _) {}
left, right, output = 'x' * size, 'y' * size, +''
expected_row = '[' + left + '](' + right + ')'
expected = scenario == 'growing' ? expected_row * 100 : expected_row
2000.times do |index|
  output = +'' if scenario == 'fresh'
  output.clear if scenario != 'growing' || index % 100 == 0
  result = operation.call(callback, output, left, right)
  correct = scenario == 'growing' ? output.bytesize == expected_row.bytesize * (index % 100 + 1) && (index % 100 != 99 || output == expected) : output == expected
  raise 'warmup mismatch' unless result.equal?(output) && correct
end
GC.start
initial = GC.stat(:total_allocated_objects)
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC)
case scenario
when 'growing'
  iterations.times do |index|
    output.clear if index % 100 == 0
    operation.call(callback, output, left, right)
  end
when 'fresh'
  iterations.times do
    output = +''
    operation.call(callback, output, left, right)
  end
else
  iterations.times do
    output.clear
    operation.call(callback, output, left, right)
  end
end
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall
spent = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
allocated = GC.stat(:total_allocated_objects) - initial
raise 'result mismatch' unless output == expected
GC.start
status = File.read('/proc/self/status')
puts JSON.generate(runtime: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, mode: mode, scenario: scenario,
                   input_bytes_each: size, iterations: iterations, warmup: 2000, result_bytes: output.bytesize,
                   result_sha256: Digest::SHA256.hexdigest(output),
                   cpu_seconds: spent, wall_seconds: elapsed, allocated_objects: allocated,
                   rss_kib: status[/^VmRSS:\s+(\d+)/, 1].to_i, peak_rss_kib: status[/^VmHWM:\s+(\d+)/, 1].to_i,
                   affinity: status[/^Cpus_allowed_list:\s+(.*)/, 1],
                   buffer_lifetime: scenario == 'growing' ? '100 rows then clear' : scenario == 'fresh' ? 'fresh per row' : 'clear per row',
                   stats: %w[ruby pieces].include?(mode) ? {} : TumblerClassNative.stats)
