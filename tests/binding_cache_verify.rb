# frozen_string_literal: true
require 'json'
require 'weakref'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'

directory, mode, probe = ARGV
if %w[hash weakkey missing override bind].include?(probe)
  if probe == 'bind'
    UnboundMethod.class_eval { def bind(_receiver); raise 'overridden bind'; end }
  elsif probe == 'override'
    ObjectSpace::WeakMap.class_eval { def [](_key); raise 'overridden WeakMap getter'; end }
  else
    ObjectSpace.send(:remove_const, :WeakMap)
    ObjectSpace.const_set(:WeakMap, probe == 'hash' ? Hash : ObjectSpace::WeakKeyMap) unless probe == 'missing'
  end
end
GC.stress = true if probe == 'gc-load'
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('predicate_fixture.rb', __dir__))
GC.stress = false if probe == 'gc-load'
checks = 0
check = ->(condition, message) { raise message unless condition; checks += 1 }
enabled = info[:stats].call[:binding_cache_enabled]
check.call(enabled == (mode != 'mismatch' && (probe.nil? || probe == 'gc-load')), 'incorrect cache activation')
host = PredicateFixture::Host.new
target = PredicateFixture::Target.new
array = [nil, target, Object.new]
20.times { check.call(host.send(:selected, array) == [target], 'cached select mismatch') }
stats = info[:stats].call
if !enabled
  check.call(stats[:binding_cache_hits] == 0 && stats[:binding_cache_misses] == 0, 'disabled cache used')
  puts JSON.generate(checks: checks, stats: stats)
  exit
end
check.call(stats[:binding_cache_hits] > 0 && stats[:binding_cache_misses] > 0, 'cache not exercised')
map = ObjectSpace.each_object(ObjectSpace::WeakMap).find { |candidate| candidate.key?(host) }
check.call(!map.nil?, 'cache map not found')
payload = map[host]
other = PredicateFixture::Host.new
other.send(:selected, array)
other_payload = map[other]
[Object.new, other_payload, nil].each do |foreign|
  map[host] = foreign
  check.call(host.send(:selected, array) == [target], 'foreign weak value trusted')
end
%i[dup clone].each do |operation|
  begin
    payload.send(operation)
    raise 'opaque payload copied through an incompatible allocator'
  rescue TypeError
    check.call(true, 'opaque payload cannot be copied')
  end
end
payload = other_payload = nil
require 'objspace'
keepers = ObjectSpace.each_object.select { |object| object.class.name.nil? && ObjectSpace.dump(object).include?('Tumbler/class-native-roots') }
check.call(!keepers.empty?, 'native root keeper not found')
keepers.each do |keeper|
  %i[dup clone].each do |operation|
    begin
      keeper.send(operation)
      raise 'native root keeper copied through an incompatible allocator'
    rescue TypeError
      check.call(true, 'native root keeper cannot be copied')
    end
  end
end

# Compaction can clear weak values while the receiver remains alive. Rebind
# safely on a miss; never retain a dead pointer or assume a cache survives GC.
before = info[:stats].call[:binding_cache_misses]
5.times do
  GC.start
  GC.compact
  check.call(host.send(:selected, array) == [target], 'weak-value collection/compaction mismatch')
end
check.call(info[:stats].call[:binding_cache_misses] > before, 'collected cache did not rebind')

# A cached Method and its receiver form a graph reachable only through a weak
# value. Neither the key nor that graph may retain an otherwise dead receiver.
make_weak = -> do
  receiver = PredicateFixture::Host.new
  receiver.send(:selected, array)
  WeakRef.new(receiver)
end
weak = make_weak.call
5.times { GC.start; GC.compact }
check.call(!weak.weakref_alive?, 'binding cache retained dead receiver')

# A new singleton class changes the binding context even when lookup still
# selects the same installed wrapper.
before = info[:stats].call[:binding_cache_misses]
host.define_singleton_method(:unrelated) { :value }
check.call(host.send(:selected, array) == [target], 'singleton class context mismatch')
check.call(info[:stats].call[:binding_cache_misses] > before, 'changed class context not rebound')
frozen_host = PredicateFixture::Host.new.freeze
check.call(frozen_host.send(:selected, array) == [target], 'cache wrote into frozen receiver')

# Saved wrappers keep their original body; live ordinary dispatch observes
# replacements and prepends. The original lexical constant remains live.
saved = host.method(:selected)
override = Module.new { def selected(_args); :prepended; end }
host.singleton_class.prepend(override)
check.call(host.send(:selected, array) == :prepended, 'live prepend ignored')
check.call(saved.call(array) == [target], 'saved wrapper lost original body')
PredicateFixture.send(:remove_const, :Target)
PredicateFixture.const_set(:Target, Object)
check.call(saved.call(array) == array, 'cached method froze lexical constant')
PredicateFixture.send(:remove_const, :Target)
PredicateFixture.const_set(:Target, target.class)

# Captured primitives must survive Ruby replacements after installation,
# including a miss which needs the original UnboundMethod#bind.
patches = [[ObjectSpace::WeakMap, :[], 1], [ObjectSpace::WeakMap, :[]=, 2], [UnboundMethod, :bind, 1], [Method, :call, -1]]
patches.each do |owner, name, _arity|
  original = owner.instance_method(name)
  begin
    owner.define_method(name) { |*_args| raise 'replaced binding primitive' }
    receiver = PredicateFixture::Host.new
    2.times { check.call(receiver.send(:selected, array) == [target], 'captured primitive changed') }
  ensure
    owner.define_method(name, original)
  end
end

# Suspend the original body after caching; other calls and collection must not
# change that Method's receiver or incoming caller block.
retained = nil
custom = Object.new
custom.define_singleton_method(:select) do |&block|
  retained = block
  Fiber.yield(:paused)
  [block.call(target)]
end
receiver = PredicateFixture::Host.new
fiber = Fiber.new { receiver.send(:selected, custom) { |value| [:caller, value] } }
check.call(fiber.resume == :paused, 'cached call did not suspend')
20.times { PredicateFixture::Host.new.send(:selected, array) }
GC.start
GC.compact
check.call(fiber.resume == [true], 'suspended cached invocation changed')
check.call(retained.binding.eval('self').equal?(receiver), 'retained binding lost receiver')
check.call(retained.binding.eval('args').equal?(custom), 'retained binding lost argument')
check.call(retained.binding.eval('yield(:token)') == [:caller, :token], 'retained binding lost caller block')
check.call(retained.binding.local_variables.sort == [:args], 'retained binding exposes compiler locals')

before = info[:stats].call
trace = TracePoint.new(:c_call) { |_event| }
trace.enable
check.call(PredicateFixture::Host.new.send(:selected, array) == [target], 'traced fallback mismatch')
trace.disable
check.call(host.method(:rejected).call(array) == [nil, array.last], 'sticky traced fallback mismatch')
after = info[:stats].call
check.call(after[:binding_cache_hits] == before[:binding_cache_hits] && after[:binding_cache_misses] == before[:binding_cache_misses], 'trace history did not disable cache')
puts JSON.generate(checks: checks, ruby: RUBY_DESCRIPTION, stats: after)
