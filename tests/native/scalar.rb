# frozen_string_literal: true

def verify_scalar_strings(original)
  values = ['', 'a', 'é', '世界', "a\0b", 'x' * 23, 'x' * 4096, nil, false, 42]
  values.product(values).each do |left, right|
    %i[response_cost response_length scalar_two_queries scalar_dead_string].each { |name| compare(original, name, left, right) }
  end
  boundaries = [-2**100, -2**63, -2**62, -1, 0, 1, 2**62 - 1, 2**62, 2**100, nil, 1.5, 'bad']
  values.each do |value|
    %i[scalar_alias scalar_overflow scalar_machine_overflow scalar_truth scalar_nil scalar_mixed_branch scalar_constructing_branch scalar_loop scalar_nested_write scalar_query_stringify].each do |name|
      compare(original, name, value)
    end
    boundaries.each do |number|
      %i[scalar_rebind scalar_dead_overflow scalar_branch scalar_branch_overflow scalar_nested_branch scalar_branch_shared scalar_lazy_input scalar_less scalar_less_equal].each do |name|
        compare(original, name, value, number)
      end
    end
  end
  [nil, false, true, 0, '', Object.new].each { |condition| compare(original, :conditional_bytesize, 'value', condition) }
  values.each { |value| compare(original, :scalar_bad_literal, value) }
  untaken = Object.new
  count = 0
  untaken.define_singleton_method(:bytesize) { count += 1; raise 'must remain untaken' }
  compare(original, :scalar_unused_query, 'long value', untaken)
  assert(count == 0, 'entry guard fallback does not execute an untaken query')
  random = Random.new(20261005)
  encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE Shift_JIS ISO-8859-1 ISO-2022-JP]
  200.times do
    a, b = 2.times.map { random.bytes(random.rand(0..30)).force_encoding(encodings.sample(random: random)) }
    compare(original, :response_cost, a, b)
    compare(original, :scalar_two_queries, a, b)
  end
  target = +'before'
  converter = Object.new
  calls = 0
  converter.define_singleton_method(:to_s) { calls += 1; target.replace('a longer after'); GC.start; GC.compact; 'body' }
  expected = original.response_cost(target, converter)
  target.replace('before')
  actual = TumblerNative.response_cost(target, converter)
  assert(expected == actual && calls == 2, 'scalar fallback captures Strings before later conversion effects')
  log = []
  later = Object.new
  later.define_singleton_method(:to_s) { log << :later; 'body' }
  compare(original, :scalar_dead_string, 'x'.encode('UTF-16LE'), later)
  assert(log.empty?, 'scalar return does not erase a dead construction failure')
  # An operator executed in a dead scalar assignment must still be invoked in fallback.
  adjustment = Object.new
  adjustment.define_singleton_method(:coerce) { |number| log << number; [number, 2] }
  compare(original, :scalar_dead_overflow, '', adjustment)
  assert(log == [2, 2], 'scalar input coercion is neither erased nor repeated')

  %i[response_cost scalar_nested_branch scalar_branch_overflow].each do |name|
    args = name == :response_cost ? %w[title body] : ['value', 100]
    ruby_call, native_call = original.method(name), TumblerNative.method(name)
    10.times { ruby_call.call(*args); native_call.call(*args) }
    begin
      GC.start
      GC.disable
      before = GC.stat(:total_allocated_objects)
      100.times { ruby_call.call(*args) }
      ruby_allocations = GC.stat(:total_allocated_objects) - before
      before = GC.stat(:total_allocated_objects)
      100.times { native_call.call(*args) }
      native_allocations = GC.stat(:total_allocated_objects) - before
      assert(native_allocations <= 2 && ruby_allocations - native_allocations >= 100,
             "#{name} retains zero heap allocations through scalar control flow")
    ensure
      GC.enable
    end
  end
  assert(TumblerNative.scalar_overflow('') == 9223372036854775806, 'Fixnum-range bailout preserves Bignum')
  assert(TumblerNative.scalar_machine_overflow('') == 18446744073709551608, 'machine-overflow bailout preserves Bignum')
  assert(TumblerNative.scalar_truth('') == 1, 'zero is truthy in scalar condition')
  old_compact = GC.auto_compact
  begin
    GC.auto_compact = true
    GC.stress = true
    3.times do
      compare(original, :response_cost, +'é', +'世界')
      compare(original, :scalar_overflow, +'a')
      compare(original, :scalar_alias, converter)
    end
  ensure
    GC.stress = false
    GC.auto_compact = old_compact
  end
  manifest = JSON.parse(File.read(File.join(ROOT, 'build/native-tests/manifest.json')))
  paths = manifest.fetch('scalar_string_paths').to_h { |path| [path.fetch('name'), path] }
  %w[response_cost response_length scalar_rebind scalar_two_queries scalar_alias scalar_less scalar_less_equal scalar_overflow scalar_machine_overflow scalar_dead_overflow scalar_dead_string scalar_branch scalar_truth scalar_branch_overflow scalar_nested_branch scalar_branch_shared scalar_lazy_input scalar_unused_query scalar_bad_literal scalar_nil written_bytesize conditional_bytesize nonterminal_bytesize].each do |name|
    assert(paths.key?(name), "scalar plan for #{name}")
  end
  %w[scalar_mixed_branch scalar_constructing_branch scalar_loop scalar_nested_write scalar_query_stringify direct_bytesize].each do |name|
    assert(!paths.key?(name), "scalar boundary for #{name}")
  end
  ir = JSON.parse(File.read(File.join(ROOT, 'build/native-tests/ruby-ir.json')))
  plan = ir.fetch('scalar_strings').find { |entry| entry['name'] == 'scalar_rebind' }
  assert(plan.fetch('integer_arguments') == [1], 'numeric argument has a separate immediate-Integer guard')
  saved = plan.fetch('bindings').find { |binding| binding['name'] == 'saved' }
  original_length = plan.fetch('bindings').find { |binding| binding['name'] == 'length' && binding['version'] == 0 }
  assert(saved['value'] == original_length['value'], 'scalar alias retains its earlier local version')
  # Cached invalid/mixed literal facts must still reject the pure fast path.
  operation = TumblerNative.method(:scalar_bad_literal)
  begin
    GC.start
    GC.disable
    before = GC.stat(:total_allocated_objects)
    100.times { operation.call('value') }
    allocations = GC.stat(:total_allocated_objects) - before
    assert(allocations >= 100, 'literal metadata cache retains conservative invalid/encoding guards')
  ensure
    GC.enable
  end
end

def verify_scalar_operators(original)
  %i[+ - * < <= > >= ==].each do |operator|
    saved = Integer.instance_method(operator)
    begin
      Integer.define_method(operator) do |other|
        result = saved.bind_call(self, other)
        result.is_a?(Integer) ? saved.bind_call(result, 1) : !result
      end
      compare(original, :scalar_rebind, 'value', 3)
      compare(original, :scalar_branch, 'value', 4)
      compare(original, :response_cost, 'title', 'body')
      compare(original, :scalar_less, 'value', 4)
      compare(original, :scalar_less_equal, 'value', 4)
    ensure
      Integer.define_method(operator, saved)
    end
  end
  saved_multiply = Integer.instance_method(:*)
  begin
    Integer.class_eval { private :* }
    compare(original, :response_cost, 'title', 'body')
    Integer.class_eval { protected :* }
    compare(original, :scalar_rebind, 'value', 3)
  ensure
    Integer.define_method(:*, saved_multiply)
    Integer.class_eval { public :* }
  end
  saved_bytesize = String.instance_method(:bytesize)
  begin
    String.define_method(:bytesize) { :not_an_integer }
    compare(original, :response_cost, 'title', 'body')
    compare(original, :scalar_two_queries, 'title', 'body')
  ensure
    String.define_method(:bytesize, saved_bytesize)
  end
  saved_plus = Integer.instance_method(:+)
  begin
    count = 0
    Integer.define_method(:*) do |other|
      count += 1
      saved_multiply.bind_call(self, other)
    end
    expected = original.scalar_dead_overflow('', 2)
    expected_count = count
    count = 0
    actual = TumblerNative.scalar_dead_overflow('', 2)
    assert(expected == actual && count == expected_count && count == 1, 'dead scalar operator effects retained')
  ensure
    Integer.define_method(:*, saved_multiply)
  end
  begin
    converter = Object.new
    converter.define_singleton_method(:to_s) do
      Integer.define_method(:+) { |other| saved_plus.bind_call(self, other) - 1 }
      'body'
    end
    expected = original.response_cost('title', converter)
    Integer.define_method(:+, saved_plus)
    actual = TumblerNative.response_cost('title', converter)
    assert(expected == actual, 'scalar dispatch observes redefinition during conversion')
  ensure
    Integer.define_method(:+, saved_plus)
  end
end

def verify_scalar_guards
  # Restoring a redefined built-in does not restore its basic-definition flag.
  # Each probe needs a fresh VM, or an unrelated earlier mutation could mask
  # the missing dependency check we are trying to detect.
  probes = %w[+ - * < <= > >= == string_plus bytesize private_multiply protected_multiply]
  probes.each do |probe|
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'scalar-guard-probe.rb'), probe)
    assert(status.success? && stdout.include?('PASS:'), "isolated scalar dependency #{probe}: #{stderr}")
  end
end
