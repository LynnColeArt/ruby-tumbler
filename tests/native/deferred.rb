# frozen_string_literal: true

# Run before global String#+ mutation tests; restored methods still invalidate
# the basic-operator flag, which correctly disables these guarded paths.
def verify_deferred(original)
  values = ['', 'a', 'é', '世界', "a\0b", 'x' * 23, 'x' * 4096, nil, false, 42, :hello]
  values.product(values).each do |left, right|
    compare_strings(original, :staged_page, left, right)
    compare_strings(original, :parameter_alias, left, right)
    compare_strings(original, :discarded_fragment, left, right)
  end
  values.each do |value|
    %i[reuse_fragment rebind_fragment return_fragment reassigned_unused nested_string_write uninitialized_string too_many_pieces].each do |name|
      args = name == :reassigned_unused ? [value, 'other'] : [value]
      compare_strings(original, name, *args)
    end
    compare_strings(original, :deferred_branch, value, true)
    compare_strings(original, :deferred_branch, value, false)
    assert(TumblerNative.return_borrowed(value).equal?(value), 'returned borrowed identity preserved')
    assert(TumblerNative.return_frozen_literal(value).equal?(original.return_frozen_literal(value)), 'returned frozen literal identity preserved')
  end
  random = Random.new(20261003)
  encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE Shift_JIS ISO-8859-1 ISO-2022-JP]
  250.times do
    left, right = 2.times.map { random.bytes(random.rand(0..30)).force_encoding(encodings.sample(random: random)) }
    %i[staged_page parameter_alias discarded_fragment].each { |name| compare_strings(original, name, left, right) }
    compare_strings(original, :discarded_plus, left, right, 'output')
  end
  subclass = Class.new(String)
  compare_strings(original, :staged_page, subclass.new('subclass'), 'body')
  singleton = +'singleton'
  singleton.define_singleton_method(:to_s) { raise 'String interpolation bypasses to_s' }
  compare_strings(original, :staged_page, singleton, 'body')
  shared = 'alias'.freeze
  compare_strings(original, :staged_page, shared, shared)
  first = TumblerNative.staged_page(shared, shared)
  second = TumblerNative.staged_page(shared, shared)
  first.clear
  assert(!first.equal?(second) && !second.frozen? && shared == 'alias' && !second.empty?, 'materialized output is fresh and independent')

  # Snapshot and once-only conversion behavior are preserved through entry fallback.
  target = +'before'
  converter = Object.new
  calls = 0
  converter.define_singleton_method(:to_s) { calls += 1; target.replace('after'); GC.start; GC.compact; 'body' }
  expected = original.staged_page(target, converter)
  target.replace('before')
  actual = TumblerNative.staged_page(target, converter)
  assert(expected == actual && actual == '<h1>before</h1><p>body</p>' && calls == 2, 'staged snapshot precedes later mutation with one conversion per execution')
  counter = Object.new
  count = 0
  counter.define_singleton_method(:to_s) { count += 1; count.to_s }
  expected = original.reuse_fragment(counter)
  count = 0
  actual = TumblerNative.reuse_fragment(counter)
  assert(expected == actual && count == 1 && actual == '<p>1</p><p>1</p>', 'aliased fragment conversion is not duplicated')
  side_effect = Object.new
  count = 0
  side_effect.define_singleton_method(:to_s) { count += 1; 'discarded' }
  compare_strings(original, :discarded_fragment, side_effect, 'output')
  assert(count == 2, 'discarded fragment conversion still runs once per execution')

  # Failure from a dead or overwritten construction precedes later conversion.
  later = Object.new
  log = []
  later.define_singleton_method(:to_s) { log << :later; 'output' }
  invalid = 'x'.encode('UTF-16LE')
  %i[discarded_fragment reassigned_unused].each do |name|
    expected = string_outcome { original.public_send(name, invalid, later) }
    actual = string_outcome { TumblerNative.public_send(name, invalid, later) }
    assert(expected == actual && expected[0] == :error && log.empty?, 'dead construction error is not removed or delayed')
  end
  expected = string_outcome { original.discarded_plus('a', nil, later) }
  actual = string_outcome { TumblerNative.discarded_plus('a', nil, later) }
  assert(expected == actual && expected[0] == :error && log.empty?, 'unused operator type error precedes output conversion')

  # to_str can mutate a future part while forming the first fragment.
  tail = +'before'
  coerced = Object.new
  coerced.define_singleton_method(:to_str) { tail.replace('after'); GC.start; GC.compact; 'b' }
  expected = original.deferred_coercion('a', coerced, tail)
  tail.replace('before')
  actual = TumblerNative.deferred_coercion('a', coerced, tail)
  assert(expected == actual && actual == 'abafter!', 'operator coercion retains effects and operand order')

  # Independent allocation assertion on the unchanged staged source.
  parts = %w[title body]
  ruby_call, native_call = original.method(:staged_page), TumblerNative.method(:staged_page)
  10.times { ruby_call.call(*parts); native_call.call(*parts) }
  begin
    GC.start
    GC.disable
    before = GC.stat(:total_allocated_objects)
    100.times { ruby_call.call(*parts) }
    ruby_allocations = GC.stat(:total_allocated_objects) - before
    before = GC.stat(:total_allocated_objects)
    100.times { native_call.call(*parts) }
    native_allocations = GC.stat(:total_allocated_objects) - before
    assert(ruby_allocations - native_allocations >= 200, 'unchanged staged source removes two allocations per call')
  ensure
    GC.enable
  end
  old_compact = GC.auto_compact
  begin
    GC.auto_compact = true
    GC.stress = true
    3.times do
      compare_strings(original, :staged_page, +'é', +'世界')
      compare_strings(original, :reuse_fragment, +'value')
      compare_strings(original, :discarded_fragment, side_effect, +'output')
    end
  ensure
    GC.stress = false
    GC.auto_compact = old_compact
  end

  manifest = JSON.parse(File.read(File.join(ROOT, 'build/native-tests/manifest.json')))
  paths = manifest.fetch('deferred_string_paths').to_h { |path| [path.fetch('name'), path] }
  %w[staged_page reuse_fragment rebind_fragment discarded_fragment discarded_plus return_fragment parameter_alias deferred_coercion reassigned_unused].each do |name|
    assert(paths.key?(name), "deferred plan exists for #{name}")
  end
  %w[return_borrowed return_frozen_literal deferred_branch nested_string_write uninitialized_string too_many_pieces].each do |name|
    assert(!paths.key?(name), "deferred plan excluded for #{name}")
  end
  ir = JSON.parse(File.read(File.join(ROOT, 'build/native-tests/ruby-ir.json')))
  plans = ir.fetch('deferred_strings').to_h { |plan| [plan.fetch('name'), plan] }
  reuse = plans.fetch('reuse_fragment').fetch('bindings')
  assert(reuse[0].fetch('value') == reuse[1].fetch('value'), 'aliases share one virtual allocation ID')
  rebind = plans.fetch('parameter_alias').fetch('bindings')
  assert(rebind.find { |binding| binding['name'] == 'value' }.fetch('version') == 1, 'parameter reassignment records a new local version')
  dead = plans.fetch('discarded_plus')
  output_atoms = dead.fetch('output_pieces').map { |index| dead.fetch('atoms')[index] }
  assert(!output_atoms.include?('argv[0]') && dead.fetch('constructions').any? { |node| node['op'] == 'plus' }, 'dead plus retains a guard/check despite exclusion from output')
  ignored = plans.fetch('ignored_argument')
  assert(!ignored.fetch('atoms').include?('argv[2]'), 'unobserved raw alias does not impose a String guard')
  compare_strings(original, :ignored_argument, 'title', 'body', Object.new)
  original_call, compiled_call = original.method(:ignored_argument), TumblerNative.method(:ignored_argument)
  inputs = ['title', 'body', Object.new]
  10.times { original_call.call(*inputs); compiled_call.call(*inputs) }
  begin
    GC.start
    GC.disable
    before = GC.stat(:total_allocated_objects)
    100.times { original_call.call(*inputs) }
    ruby_allocations = GC.stat(:total_allocated_objects) - before
    before = GC.stat(:total_allocated_objects)
    100.times { compiled_call.call(*inputs) }
    native_allocations = GC.stat(:total_allocated_objects) - before
    assert(ruby_allocations - native_allocations >= 200, 'irrelevant Object argument does not disable allocation removal')
  ensure
    GC.enable
  end

  # A mutable-literal source must remain fresh without mutating its pool.
  output = File.join(ROOT, 'build/deferred-mutable-tests')
  FileUtils.mkdir_p(output)
  path = File.join(output, 'input.rb')
  source = "# frozen_string_literal: false\ndef staged_mutable(value); first = 'a' + value; second = 'z'; first + second; end\n"
  File.write(path, source)
  Tumbler::Build.new.compile(path, output)
  require File.join(output, 'tumbler_native.so')
  mutable = Object.new.extend(Module.new { module_eval(source, path) })
  compare_strings(mutable, :staged_mutable, 'value')
  compare_strings(mutable, :staged_mutable, invalid)
  fresh = TumblerNative.staged_mutable('value')
  fresh.clear
  assert(TumblerNative.staged_mutable('value') == 'avaluez', 'mutable literal pool stays independent of output mutation')
end

def verify_deferred_operators(original)
  saved_plus = String.instance_method(:+)
  calls = []
  begin
    String.define_method(:+) do |other|
      calls << [self.dup, other]
      saved_plus.bind_call(self, other).concat('!')
    end
    %i[staged_page discarded_plus].each do |name|
      args = name == :staged_page ? %w[title body] : %w[left right output]
      calls.clear
      expected = original.public_send(name, *args)
      expected_calls = calls.dup
      calls.clear
      actual = TumblerNative.public_send(name, *args)
      assert(expected == actual && expected_calls == calls && calls.length == 1, 'deferred path respects even discarded operator effects')
    end
    String.class_eval { private :+ }
    compare_strings(original, :staged_page, 'title', 'body')
    compare_strings(original, :discarded_plus, 'left', 'right', 'output')
    # Interpolation-only regions do not depend on String#+.
    compare_strings(original, :discarded_fragment, 'discard', 'output')
  ensure
    String.define_method(:+, saved_plus)
    String.class_eval { public :+ }
  end
end
