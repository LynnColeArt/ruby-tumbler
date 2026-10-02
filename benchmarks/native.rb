# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require "etc"
require_relative "../examples/arithmetic"
require File.expand_path("tumbler_native.so", ARGV.fetch(0, "build/native"))

def measure
  100.times { yield }
  GC.start
  before = GC.stat(:total_allocated_objects)
  cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond)
  wall = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
  checksum = 0
  2000.times { checksum += yield }
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) - wall
  elapsed_cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond) - cpu
  { wall_ns: elapsed, cpu_ns: elapsed_cpu, checksum: checksum,
    allocated_objects: GC.stat(:total_allocated_objects) - before }
end

samples = []
%w[entry loop].each do |scenario|
  5.times do |repeat|
    # Alternate order to reduce consistent first/second effects.
    (repeat.even? ? %w[ruby native] : %w[native ruby]).each do |implementation|
      sample = if scenario == "entry"
        measure { implementation == "ruby" ? add(40, 2) : TumblerNative.add(40, 2) }
      else
        measure { implementation == "ruby" ? sum_to(1000) : TumblerNative.sum_to(1000) }
      end
      expected = scenario == "entry" ? 42 * 2000 : 499500 * 2000
      raise "benchmark output changed" unless sample[:checksum] == expected
      samples << sample.merge(scenario: scenario, implementation: implementation, repeat: repeat + 1)
    end
  end
end
medians = samples.group_by { |sample| [sample[:scenario], sample[:implementation]].join("/") }.transform_values do |group|
  %i[wall_ns cpu_ns allocated_objects].to_h { |key| [key, group.map { |sample| sample[key] }.sort[2]] }
end
manifest = JSON.parse(File.read(File.join(ARGV.fetch(0, "build/native"), "manifest.json")))
report = {
  schema_version: 1, recorded_at: Time.now.utc.iso8601, runtime: RUBY_DESCRIPTION,
  environment: { kind: "docker", kernel: Etc.uname,
                 cpu_model: File.read("/proc/cpuinfo")[/^model name\s*:\s*(.+)$/, 1],
                 memory_limit_bytes: 1024**3, pids_limit: 128, network: "none" },
  yjit_enabled: RubyVM::YJIT.enabled?, zjit_enabled: RubyVM::ZJIT.enabled?,
  configuration: { iterations: 2000, warmup: 100, repeats: 5, loop_limit: 1000,
                   same_process: true, order: "alternating", compiler_manifest: manifest },
  samples: samples, medians: medians,
  limitation: "Arithmetic microbenchmark; no Rails, RSS, or retained-memory claim"
}
FileUtils.mkdir_p("benchmarks/results")
report_path = ARGV.fetch(1, "benchmarks/results/native.json")
File.write(report_path, JSON.pretty_generate(report) + "\n")
puts JSON.pretty_generate(medians)
puts "Saved #{report_path}"
