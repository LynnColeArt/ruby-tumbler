# frozen_string_literal: true
require_relative '../compiler/template_sinks'
unit, plan = ARGV
tag = ActionView::Helpers::TagHelper::TagBuilder
Tumbler::ClassLoader.install(unit, source: tag.instance_method(:content_tag_string).source_location.first)
Tumbler::TemplateSinks.install(plan)
view = ActionView::Base.empty
output = ActionView::OutputBuffer.new
name, path = 'Product', '/products/1'
1000.times { output.raw_buffer.clear; TumblerClassNative.append_link(output, view, name, path) }
GC.start
before = TumblerClassNative.stats
iterations = 200_000
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
iterations.times { output.raw_buffer.clear; TumblerClassNative.append_link(output, view, name, path) }
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
raise 'response mismatch' unless output.raw_buffer == '<a href="/products/1">Product</a>'
after = TumblerClassNative.stats
delta = after.to_h { |key, value| [key, value - before.fetch(key)] }
puts JSON.generate(ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, iterations: iterations, cpu_seconds: cpu,
                   affinity: File.read('/proc/self/status')[/^Cpus_allowed_list:\s+(.*)/, 1],
                   input: {name: name, path: path}, stats: delta, active_frames: after[:active_frames])
