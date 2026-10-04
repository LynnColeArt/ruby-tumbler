# frozen_string_literal: true
require 'fiddle'

module TumblerSteady
  AFFINITY = Fiddle::Function.new(Fiddle::Handle::DEFAULT['sched_setaffinity'],
    [Fiddle::TYPE_INT, Fiddle::TYPE_SIZE_T, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT)

  def self.pin(cpu)
    raise 'CPU outside supported mask' unless (0...1024).cover?(cpu)
    mask = "\0".b * 128
    mask.setbyte(cpu / 8, 1 << (cpu % 8))
    Dir.glob('/proc/self/task/*').each do |path|
      raise 'sched_setaffinity failed' unless AFFINITY.call(File.basename(path).to_i, mask.bytesize, mask) == 0
    end
    snapshot(cpu)
  end

  def self.snapshot(cpu)
    tasks = Dir.glob('/proc/self/task/*/status').to_h do |path|
      status = File.read(path)
      allowed = status[/^Cpus_allowed_list:\s*(.+)$/, 1]
      raise "thread escaped affinity: #{allowed}" unless allowed == cpu.to_s
      [path.split('/')[-2], {allowed: allowed,
        voluntary_switches: status[/^voluntary_ctxt_switches:\s*(\d+)/, 1].to_i,
        involuntary_switches: status[/^nonvoluntary_ctxt_switches:\s*(\d+)/, 1].to_i}]
    end
    {cpu: cpu, tasks: tasks, host_cpu_ticks: File.readlines('/proc/stat').find { |line| line.start_with?("cpu#{cpu} ") },
     loadavg: File.read('/proc/loadavg').strip,
     frequency_khz: File.read("/sys/devices/system/cpu/cpu#{cpu}/cpufreq/scaling_cur_freq").to_i}
  end
end
