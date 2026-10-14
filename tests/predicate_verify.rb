# frozen_string_literal: true
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'

info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: File.expand_path('predicate_fixture.rb', __dir__))
host = PredicateFixture::Host.new
target_class = PredicateFixture::Target
checks = 0
check = ->(condition, message) { raise message unless condition }
capture = ->(&block) do
  [:value, block.call]
rescue => error
  [:error, error.class.name, error.message]
end
methods = %w[rejected selected detected]
if ARGV[2] == 'late-trace'
  run = ->(method) do
    PredicateFixture.send(:remove_const, :Target)
    calls, seen = 0, []
    trace = TracePoint.new(:c_call) { |event| seen << event.self if event.method_id == :is_a? }
    PredicateFixture::Helpers.define_singleton_method(:const_missing) do |constant|
      raise 'unexpected constant' unless constant == :Target
      calls += 1
      trace.enable if calls == 1
      Object
    end
    value = method.call([nil, false, 1])
    trace.disable
    PredicateFixture::Helpers.singleton_class.send(:remove_method, :const_missing)
    PredicateFixture.const_set(:Target, target_class)
    [value, calls, seen]
  end
  actual = run.call(host.method(:rejected))
  expected = run.call(info[:originals].fetch('rejected').bind(host))
  check.call(actual == expected && actual == [[], 3, [nil, false, 1]], 'tracing enabled inside constant lookup lost predicate calls')
  stats = info[:stats].call
  check.call(stats[:array_predicates] == 1 && stats[:predicate_dynamic_items] == 3 && stats[:active_frames] == 0, 'late tracing did not continue the native loop safely')
  puts JSON.generate(checks: 2, stats: stats)
  exit
end
objects = [nil, false, true, 17, :symbol, 'text', {}, Object.new, target_class.new, Class.new(target_class).new]
methods.each do |name|
  [[], *objects.map { |v| [v] }, objects, objects.reverse, objects * 3].each do |array|
    expected = info[:originals].fetch(name).bind_call(host, array)
    actual = host.send(name, array)
    check.call(actual == expected, "value mismatch: #{name}")
    check.call(name == 'detected' ? actual.equal?(expected) : !actual.equal?(array) && !actual.equal?(host.send(name, array)), 'result alias/freshness mismatch')
    checks += 2
  end
  [nil, false, Object.new, Class.new(Array).new(objects)].each do |value|
    expected = capture.call { info[:originals].fetch(name).bind_call(host, value) }
    actual = capture.call { host.send(name, value) }
    check.call(actual == expected, "non-Array/subclass mismatch: #{name}")
    checks += 1
  end
end

# Autoload executes once at the original constant expression, after the current
# element was fetched, and can mutate the Array before the predicate runs.
%w[rejected detected].each do |name|
  observations = [info[:originals].fetch(name).bind(host), host.method(name)].each_with_index.map do |method, index|
    item = target_class.new
    array = [item, nil]
    path = "/tmp/tumbler-predicate-autoload-#{Process.pid}-#{name}-#{index}.rb"
    calls = 0
    $tumbler_predicate_autoload = -> { calls += 1; array[0] = :replacement }
    File.write(path, "$tumbler_predicate_autoload.call\nPredicateFixture::Target = Object\n")
    PredicateFixture.send(:remove_const, :Target)
    PredicateFixture.autoload(:Target, path)
    value = method.call(array)
    value = :old if value.equal?(item)
    value = value.map { |v| v.equal?(item) ? :old : v } if Array === value
    PredicateFixture.send(:remove_const, :Target)
    PredicateFixture.const_set(:Target, target_class)
    File.unlink(path)
    [value, calls, array[0]]
  end
  check.call(observations[0] == observations[1] && observations[0][1] == 1, "autoload callback mismatch: #{name}")
  checks += 1
end
$tumbler_predicate_autoload = nil
check.call(methods.all? { |name| PredicateFixture::Helpers.private_instance_methods(false).include?(name.to_sym) }, 'module visibility changed')
checks += 1

# An overridden predicate can return any Ruby object, not only true/false.
[nil, false, true, 0, [], Object.new].each do |answer|
  item = Object.new
  item.define_singleton_method(:is_a?) { |target| answer }
  methods.each do |name|
    expected = info[:originals].fetch(name).bind_call(host, [item])
    actual = host.send(name, [item])
    check.call(actual == expected, 'predicate truthiness differs')
    checks += 1
  end
end

# Mutating predicates exercise the current-slot behavior of select and the
# old yielded-value behavior of reject/detect, as well as growing/shrinking loops.
methods.each do |name|
  %i[replace clear append replace_predicate replace_constant raise].each do |action|
    observations = [info[:originals].fetch(name).bind(host), host.method(name)].map do |method|
      log = []
      actor, later = Object.new, Object.new
      array = [actor, later]
      actor.define_singleton_method(:is_a?) do |target|
        log << [:first, target.equal?(target_class)]
        case action
        when :replace then array[0] = :replacement
        when :clear then array.clear
        when :append then array << target_class.new
        when :replace_predicate then later.define_singleton_method(:is_a?) { |t| log << [:later, t.equal?(target_class)]; true }
        when :replace_constant
          PredicateFixture.send(:remove_const, :Target)
          PredicateFixture.const_set(:Target, String)
        when :raise then raise 'predicate failed after write'
        end
        action == :replace || action == :clear || action == :append
      end
      result = capture.call { method.call(array) }
      normalize = ->(v) do
        if v.equal?(actor) then :actor
        elsif v.equal?(later) then :later
        elsif target_class === v then :target
        else v end
      end
      value = result[0] == :error ? result : Array === result[1] ? result[1].map(&normalize) : normalize.call(result[1])
      PredicateFixture.send(:remove_const, :Target)
      PredicateFixture.const_set(:Target, target_class)
      [value, log, array.map(&normalize)]
    end
    check.call(observations[0] == observations[1], "mutation/restart mismatch: #{name}/#{action}: #{observations.inspect}")
    checks += 1
  end
end

# Constant lookup remains inside each iteration. const_missing can mutate the
# already-fetched element; it must not be hoisted, duplicated or cached.
methods.each do |name|
  observations = [info[:originals].fetch(name).bind(host), host.method(name)].map do |method|
    item = target_class.new
    array = [item, item]
    calls = 0
    PredicateFixture.send(:remove_const, :Target)
    PredicateFixture::Helpers.define_singleton_method(:const_missing) do |constant|
      raise 'wrong constant' unless constant == :Target
      calls += 1
      array[0] = :replacement if calls == 1
      calls == 1 ? target_class : String
    end
    value = method.call(array)
    value = value.map { |v| v.equal?(item) ? :old : v } if value.is_a?(Array)
    value = :old if value.equal?(item)
    PredicateFixture::Helpers.singleton_class.send(:remove_method, :const_missing)
    PredicateFixture.const_set(:Target, target_class)
    [value, calls]
  end
  check.call(observations[0] == observations[1], "constant callback mismatch: #{name}")
  checks += 1
end

# A private predicate and non-class constant must preserve exceptional behavior.
item = Object.new
item.define_singleton_method(:is_a?) { |target| true }
item.singleton_class.send(:private, :is_a?)
methods.each do |name|
  expected = capture.call { info[:originals].fetch(name).bind_call(host, [item]) }
  actual = capture.call { host.send(name, [item]) }
  check.call(actual == expected, 'predicate visibility differs')
  checks += 1
end
PredicateFixture.send(:remove_const, :Target)
PredicateFixture.const_set(:Target, 12)
methods.each do |name|
  expected = capture.call { info[:originals].fetch(name).bind_call(host, [nil]) }
  actual = capture.call { host.send(name, [nil]) }
  check.call(actual == expected, 'invalid constant differs')
  checks += 1
  accepting = Object.new
  accepting.define_singleton_method(:is_a?) { |target| target == 12 }
  expected = info[:originals].fetch(name).bind_call(host, [accepting])
  actual = host.send(name, [accepting])
  check.call(actual == expected, 'constant validated before dynamic predicate')
  checks += 1
end
PredicateFixture.send(:remove_const, :Target)
PredicateFixture.const_set(:Target, target_class)

# An overridden iterator receives a real Ruby block which may escape and run
# after the native caller exits. Replacement of each matters to detect too.
%w[rejected detected].each do |name|
  observations = [info[:originals].fetch(name).bind(host), host.method(name)].map do |method|
    item = Object.new
    item.define_singleton_method(:is_a?) { |target| Fiber.yield(:paused); false }
    fiber = Fiber.new { method.call([item]) }
    check.call(fiber.resume == :paused, 'predicate did not suspend')
    GC.verify_compaction_references(double_heap: true, toward: :empty)
    value = fiber.resume
    name == 'rejected' ? value.length == 1 && value[0].equal?(item) : value.nil?
  end
  check.call(observations == [true, true], 'suspended predicate lost roots')
  checks += 3
end
methods.zip(%i[reject select detect]).each do |name, operator|
  original = Array.instance_method(operator)
  held = []
  before = info[:stats].call[:array_predicates]
  begin
    Array.define_method(operator) { |&block| held << block; :held }
    expected = info[:originals].fetch(name).bind_call(host, [nil]) { |token| [:outer, token] }
    actual = host.send(name, [nil]) { |token| [:outer, token] }
    check.call(expected == actual && held.length == 2, 'iterator override lost block')
    check.call(info[:stats].call[:array_predicates] == before, 'iterator override entered native loop')
  ensure
    Array.define_method(operator, original)
  end
  GC.verify_compaction_references(double_heap: true, toward: :empty)
  observations = held.map { |block| [block.call(target_class.new), block.call(nil)] }
  check.call(observations == [[true, false], [true, false]], 'retained block changed lexical context')
  checks += 3
  bindings = held.map { |block| [block.binding.local_variables.sort, block.binding.local_variable_get(:args), block.binding.receiver.equal?(host)] }
  check.call(bindings[0] == bindings[1] && bindings[0][1] == [nil] && bindings[0][2], 'retained block binding exposed compiler locals')
  checks += 1
  forwarded = held.map { |block| [block.binding.eval('block_given?'), block.binding.eval('yield(:token)')] }
  check.call(forwarded == [[true, [:outer, :token]], [true, [:outer, :token]]], 'original fallback lost caller block in Binding')
  checks += 1
  begin
    Array.send(:private, operator)
    expected = capture.call { info[:originals].fetch(name).bind_call(host, [nil]) }
    actual = capture.call { host.send(name, [nil]) }
    check.call(actual == expected, 'iterator visibility differs')
    checks += 1
  ensure
    Array.send(:public, operator)
  end
end
each = Array.instance_method(:each)
begin
  Array.define_method(:each) { |&block| block.call(target_class.new); self }
  expected = info[:originals].fetch('detected').bind_call(host, [])
  actual = host.send(:detected, [])
  check.call(actual.class == expected.class, 'detect ignored replacement each')
  checks += 1
ensure
  Array.define_method(:each, each)
end

GC.stress = true
methods.each do |name|
  value = host.send(name, objects)
  check.call(value == info[:originals].fetch(name).bind_call(host, objects), 'GC-stressed loop differs')
end
GC.stress = false
checks += methods.length

before = info[:stats].call
if %w[native context selective].include?(ARGV[1])
  check.call(before[:array_predicates] > 0 && before[:predicate_builtin_items] > 0 && before[:predicate_dynamic_items] > 0, 'native/builtin/dynamic paths were not exercised')
else
  check.call(before[:array_predicates] == 0, 'generic/mismatch control entered native loop')
end

# Tracing must still see each predicate's actual receiver, and disables future
# optimized entries. Compare selected events only; native bodies are C entries.
observations = [info[:originals].fetch('selected').bind(host), host.method(:selected)].map do |method|
  array = [nil, false, 1]
  seen = []
  trace = TracePoint.new(:c_call) { |event| seen << event.self if event.method_id == :is_a? }
  [trace.enable { method.call(array) }, seen]
end
check.call(observations[0] == observations[1], 'trace lost predicate receiver')
host.send(:selected, objects)
check.call(info[:stats].call[:array_predicates] == before[:array_predicates], 'trace history failed to disable loop')
checks += 3
check.call(info[:stats].call[:active_frames] == 0, 'native frame leak')
puts JSON.generate(checks: checks + 1, ruby: RUBY_DESCRIPTION, stats: info[:stats].call)
