# frozen_string_literal: true
require 'json'
require 'digest'
require 'action_view'
require 'active_support/core_ext'
require_relative '../compiler/class_loader'
base, mode, scenario = ARGV
klass = ActionView::Helpers::TagHelper::TagBuilder
source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb'
Tumbler::ClassLoader.install("#{base}/#{mode}", source: source) unless mode == 'ruby'
builder = klass.new(ActionView::Base.empty)
operation = if mode == 'ruby'
  ->(output, content, options) { output << builder.content_tag_string('a', content, options, true) }
else
  ->(output, content, options) { TumblerClassNative.append_tag(output, builder, 'a', content, options, true) }
end
size = %w[large growing fresh escaped].include?(scenario) ? 8192 : 16
iterations = 100_000
warmup = 2000
content = scenario == 'escaped' ? '<>&"' * (size / 4) : 'x' * size
options = scenario == 'attributes' ? {href: '/products?a=1&b=2', class: ['one', 'two']} : nil
row = builder.content_tag_string('a', content, options, true).to_str
expected = scenario == 'growing' ? row * 100 : row
output = ActionView::OutputBuffer.new
warmup.times do |index|
  output = ActionView::OutputBuffer.new if scenario == 'fresh'
  output.raw_buffer.clear if scenario != 'growing' || index % 100 == 0
  result = operation.call(output, content, options)
  correct = scenario == 'growing' ? output.raw_buffer.bytesize == row.bytesize * (index % 100 + 1) && (index % 100 != 99 || output.raw_buffer == expected) : output.raw_buffer == expected
  raise 'warmup mismatch' unless result.equal?(output) && correct
end
GC.start
before = GC.stat
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC)
case scenario
when 'fresh'
  iterations.times { output = ActionView::OutputBuffer.new; operation.call(output, content, options) }
when 'growing'
  iterations.times do |index|
    output.raw_buffer.clear if index % 100 == 0
    operation.call(output, content, options)
  end
else
  iterations.times { output.raw_buffer.clear; operation.call(output, content, options) }
end
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall
spent = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
after = GC.stat
raise 'result mismatch' unless output.raw_buffer == expected
GC.start
status = File.read('/proc/self/status')
puts JSON.generate(runtime: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, mode: mode, scenario: scenario,
                   actionview: Gem.loaded_specs.fetch('actionview').version.to_s, input_bytes: size,
                   iterations: iterations, warmup: warmup, result_bytes: output.raw_buffer.bytesize,
                   result_sha256: Digest::SHA256.hexdigest(output.raw_buffer), cpu_seconds: spent, wall_seconds: elapsed,
                   allocated_objects: after[:total_allocated_objects] - before[:total_allocated_objects],
                   minor_gc: after[:minor_gc_count] - before[:minor_gc_count], major_gc: after[:major_gc_count] - before[:major_gc_count],
                   rss_kib: status[/^VmRSS:\s+(\d+)/, 1].to_i, peak_rss_kib: status[/^VmHWM:\s+(\d+)/, 1].to_i,
                   affinity: status[/^Cpus_allowed_list:\s+(.*)/, 1], stats: mode == 'ruby' ? {} : TumblerClassNative.stats)
