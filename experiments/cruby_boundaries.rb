# frozen_string_literal: true
require 'json'
require 'objspace'
require '/tumbler/build/cruby-internals/cruby_api_probe'

class CRubyBoundaryReceiver
  TOKEN = Object.new.freeze
  attr_reader :token
  def initialize = @token = TOKEN
end
receiver = CRubyBoundaryReceiver.new
run = TumblerCRubyAPIProbe.method(:run)
vm_stat = RubyVM.method(:stat)
gc_stat = GC.method(:stat)
gc_start = GC.method(:start)
clock = Process.method(:clock_gettime)
clock_id = Process::CLOCK_PROCESS_CPUTIME_ID
clock.call(clock_id)
own_proc = CRubyBoundaryReceiver.class_eval('-> { TOKEN }')
literal_proc = -> { 7 }
CRubyProbeSupport = Object.new.freeze
cases = %i[public_kw public guarded_public_kw guarded_public fcall_kw fcall].map do |operation|
  [operation, receiver, :token, receiver.token]
end
cases += [[:proc_literal, literal_proc, :unused, 7], [:proc_constant, own_proc, :unused, receiver.token],
          [:ancestors, String, :unused, String.ancestors],
          [:shadow_array, String, :CRubyProbeSupport, false], [:shadow, String, :CRubyProbeSupport, false]]
shift = Integer(ARGV.fetch(0)) % cases.length
cases = cases.rotate(shift)
samples = cases.map do |name, object, method, expected|
  operation = name.to_s.start_with?('proc_') ? :proc : name
  actual = run.call(object, method, operation, 2_000)
  raise "wrong result #{name}" unless actual == expected
  gc_start.call
  count = 200_000
  # Preallocate the VM snapshots so their Ruby allocations are outside the count.
  before_vm, after_vm = {}, {}
  vm_stat.call(before_vm)
  allocated = gc_stat.call(:total_allocated_objects)
  cpu = clock.call(clock_id)
  actual = run.call(object, method, operation, count)
  elapsed = clock.call(clock_id) - cpu
  allocations = gc_stat.call(:total_allocated_objects) - allocated
  vm_stat.call(after_vm)
  raise "wrong measured result #{name}" unless actual == expected
  {operation: name, calls: count, cpu_seconds: elapsed, allocated_objects: allocations,
   constant_cache_misses: after_vm[:constant_cache_misses] - before_vm[:constant_cache_misses]}
end

# A warm constant cache must still observe a replacement and refill.
before_vm = vm_stat.call
replacement = Object.new.freeze
CRubyBoundaryReceiver.send(:remove_const, :TOKEN)
CRubyBoundaryReceiver.const_set(:TOKEN, replacement)
raise 'cached value hid replacement' unless run.call(own_proc, :unused, :proc, 1).equal?(replacement)
after_vm = vm_stat.call
raise 'constant invalidation not recorded' unless after_vm[:constant_cache_invalidations] > before_vm[:constant_cache_invalidations]

# Compare only the ancestry predicate, with an existing, valid Object binding.
# A production replacement must retain its separate root identity/autoload checks.
shadow_checks = 0
%i[own private included prepended autoload inherited_root].each do |scenario|
  child = fork do
    case scenario
    when :own, :private
      String.const_set(:CRubyProbeSupport, Object.new)
      String.private_constant(:CRubyProbeSupport) if scenario == :private
    when :included, :prepended
      mod = Module.new
      mod.const_set(:CRubyProbeSupport, Object.new)
      String.send(scenario == :included ? :include : :prepend, mod)
    when :autoload
      File.write('/tmp/tumbler-internals-autoload.rb', "raise 'guard executed autoload'\n")
      mod = Module.new
      mod.autoload(:CRubyProbeSupport, '/tmp/tumbler-internals-autoload.rb')
      String.include(mod)
    end
    expected = scenario != :inherited_root
    old = run.call(String, :CRubyProbeSupport, :shadow_array, 1)
    candidate = run.call(String, :CRubyProbeSupport, :shadow, 1)
    raise "shadow mismatch #{scenario}" unless old == expected && candidate == expected
    exit! 0
  end
  Process.wait(child)
  raise "shadow predicate failed #{scenario}" unless $?.success?
  shadow_checks += 1
end
puts JSON.generate(ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, samples: samples,
  checks: cases.length * 2 + 2 + shadow_checks, replacement_observed: true, shadow_checks: shadow_checks,
  mutation_cache_invalidations: after_vm[:constant_cache_invalidations] - before_vm[:constant_cache_invalidations])
