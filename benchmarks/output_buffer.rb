# frozen_string_literal: true
require 'json'
directory, mode, jit = ARGV
raise 'invalid JIT selection' unless %w[off yjit].include?(jit)
require File.expand_path('config/application', Dir.pwd)
Rails.application.config.yjit = jit == 'yjit'
Rails.application.initialize!
raise 'JIT configuration mismatch' unless RubyVM::YJIT.enabled? == (jit == 'yjit')
if mode != 'ruby'
  require '/tumbler/compiler/class_loader'
  source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/buffers.rb'
  Tumbler::ClassLoader.install(directory, source: source)
end
iterations = Integer(ENV.fetch('TUMBLER_ITERATIONS', '200000'))
buffer = ActionView::OutputBuffer.new
raw = buffer.raw_buffer
pieces = ["<div>\n      ", "\n    </div>"].freeze
2000.times { buffer.safe_concat(pieces[0]); buffer.safe_concat(pieces[1]); raw.clear }
GC.start
before_stats = defined?(TumblerClassNative) ? TumblerClassNative.stats : {}
before_allocations = GC.stat(:total_allocated_objects)
before_cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
iterations.times do
  buffer.safe_concat(pieces[0])
  buffer.safe_concat(pieces[1])
  raise 'buffer bytes' unless raw == "<div>\n      \n    </div>"
  raw.clear
end
cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - before_cpu
allocations = GC.stat(:total_allocated_objects) - before_allocations
GC.start
status = File.read('/proc/self/status')
puts JSON.generate(mode: mode, cpu_seconds: cpu, allocated_objects: allocations, iterations: iterations,
  ruby: RUBY_DESCRIPTION, rails: Rails.version, yjit: RubyVM::YJIT.enabled?,
  affinity: status[/^Cpus_allowed_list:\s*(.*)$/, 1],
  rss_kib: status[/^VmRSS:\s+(\d+)/, 1].to_i, peak_rss_kib: status[/^VmHWM:\s+(\d+)/, 1].to_i,
  native_before: before_stats, native_after: defined?(TumblerClassNative) ? TumblerClassNative.stats : {})
