# frozen_string_literal: true

def verify_bytesize(original)
  values = ['', 'a', 'é', '世界', "a\0b", 'x' * 23, 'x' * 4096, nil, false, 42, :hello]
  values.product(values).each do |left, right|
    %i[staged_bytesize flat_bytesize discarded_bytesize inline_plus_bytesize].each do |name|
      compare(original, name, left, right)
    end
    compare(original, :discarded_plus_bytesize, left, right, 'output')
  end
  values.each do |value|
    %i[alias_bytesize direct_bytesize nonterminal_bytesize written_bytesize].each { |name| compare(original, name, value) }
    [true, false].each { |condition| compare(original, :conditional_bytesize, value, condition) }
  end
  compare(original, :literal_bytesize)
  assert(TumblerNative.staged_bytesize('é', '世界') == 24, 'bytesize counts encoded bytes, not characters')
  random = Random.new(20261004)
  encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE Shift_JIS ISO-8859-1 ISO-2022-JP]
  200.times do
    left, right = 2.times.map { random.bytes(random.rand(0..30)).force_encoding(encodings.sample(random: random)) }
    %i[staged_bytesize flat_bytesize discarded_bytesize inline_plus_bytesize].each { |name| compare(original, name, left, right) }
    compare(original, :discarded_plus_bytesize, left, right, 'output')
  end

  custom = Object.new
  count = 0
  custom.define_singleton_method(:bytesize) { count += 1; 'arbitrary return' }
  compare(original, :direct_bytesize, custom)
  assert(count == 2, 'generic bytesize invokes the receiver once per execution')
  missing = Object.new
  missing.define_singleton_method(:method_missing) { |name, *args| [name, args] }
  compare(original, :direct_bytesize, missing)
  custom.define_singleton_method(:bytesize) { raise 'length failed' }
  compare(original, :direct_bytesize, custom)
  singleton = +'singleton'
  singleton.define_singleton_method(:bytesize) { 777 }
  compare(original, :direct_bytesize, singleton)
  # Interpolation/plus produce a fresh ordinary String, not the input receiver.
  compare(original, :staged_bytesize, singleton, 'body')
  compare(original, :inline_plus_bytesize, singleton, 'body')
  subclass = Class.new(String) { def bytesize; 888; end }
  compare(original, :direct_bytesize, subclass.new('subclass'))
  compare(original, :staged_bytesize, subclass.new('subclass'), 'body')
  private_receiver = Class.new do
    private
    def bytesize; 99; end
  end.new
  compare(original, :direct_bytesize, private_receiver)

  target = +'before'
  converter = Object.new
  calls = 0
  converter.define_singleton_method(:to_s) do
    calls += 1
    target.replace('much longer after')
    GC.start
    GC.compact
    'body'
  end
  expected = original.staged_bytesize(target, converter)
  target.replace('before')
  actual = TumblerNative.staged_bytesize(target, converter)
  assert(expected == actual && actual == 26 && calls == 2, 'bytesize fallback retains earlier snapshot and once-only conversion')
  calls = 0
  repeated = Object.new
  repeated.define_singleton_method(:to_s) { calls += 1; calls.to_s }
  expected = original.alias_bytesize(repeated)
  calls = 0
  actual = TumblerNative.alias_bytesize(repeated)
  assert(expected == actual && actual == 3 && calls == 1, 'virtual alias does not duplicate conversion')
  log = []
  later = Object.new
  later.define_singleton_method(:to_s) { log << :later; 'output' }
  invalid = 'x'.encode('UTF-16LE')
  compare(original, :discarded_bytesize, invalid, later)
  compare(original, :discarded_plus_bytesize, 'left', nil, later)
  assert(log.empty?, 'dead construction still fails before later conversion')

  # Detect both all-three and last-one allocation removal, before global methods change.
  args = %w[title body]
  %i[staged_bytesize flat_bytesize].each do |name|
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
      expected_saving = name == :staged_bytesize ? 300 : 100
      assert(ruby_allocations - native_allocations >= expected_saving, "#{name} removes every String allocation")
      assert(native_allocations <= 2, "#{name} has no per-call heap allocation")
    ensure
      GC.enable
    end
  end
  old_compact = GC.auto_compact
  begin
    GC.auto_compact = true
    GC.stress = true
    3.times do
      compare(original, :staged_bytesize, +'é', +'世界')
      compare(original, :flat_bytesize, +'title', +'body')
      compare(original, :alias_bytesize, repeated)
    end
  ensure
    GC.stress = false
    GC.auto_compact = old_compact
  end
  manifest = JSON.parse(File.read(File.join(ROOT, 'build/native-tests/manifest.json')))
  paths = manifest.fetch('deferred_string_paths').to_h { |path| [path.fetch('name'), path] }
  %w[staged_bytesize flat_bytesize alias_bytesize discarded_bytesize discarded_plus_bytesize inline_plus_bytesize].each do |name|
    assert(paths.fetch(name).fetch('consumer') == 'bytesize', "length consumer selected for #{name}")
  end
  %w[direct_bytesize literal_bytesize nonterminal_bytesize conditional_bytesize written_bytesize].each do |name|
    assert(!paths.key?(name), "conservative length boundary for #{name}")
  end

  # Mutable literals participate in virtual construction too.
  output = File.join(ROOT, 'build/bytesize-mutable-tests')
  FileUtils.mkdir_p(output)
  path = File.join(output, 'input.rb')
  source = "# frozen_string_literal: false\ndef mutable_literal_bytesize; '世界'.bytesize; end\n"
  File.write(path, source)
  Tumbler::Build.new.compile(path, output)
  require File.join(output, 'tumbler_native.so')
  mutable = Object.new.extend(Module.new { module_eval(source, path) })
  compare(mutable, :mutable_literal_bytesize)
  mutable_manifest = JSON.parse(File.read(File.join(output, 'manifest.json')))
  assert(mutable_manifest.fetch('deferred_string_paths').first.fetch('consumer') == 'bytesize', 'mutable literal length is virtualized')
end

def verify_bytesize_operators(original)
  saved_plus = String.instance_method(:+)
  begin
    String.define_method(:+) { |other| saved_plus.bind_call(self, other).concat('!') }
    compare(original, :staged_bytesize, 'title', 'body')
    compare(original, :inline_plus_bytesize, 'left', 'right')
    String.class_eval { private :+ }
    compare(original, :staged_bytesize, 'title', 'body')
    # Interpolation-only length does not depend on +.
    compare(original, :flat_bytesize, 'title', 'body')
  ensure
    String.define_method(:+, saved_plus)
    String.class_eval { public :+ }
  end
  saved_bytesize = String.instance_method(:bytesize)
  begin
    calls = []
    String.define_method(:bytesize) { calls << self.dup; :custom_length }
    %i[staged_bytesize flat_bytesize alias_bytesize discarded_bytesize].each do |name|
      args = name == :alias_bytesize ? ['title'] : %w[title body]
      calls.clear
      expected = original.public_send(name, *args)
      expected_calls = calls.dup
      calls.clear
      actual = TumblerNative.public_send(name, *args)
      assert(expected == actual && expected_calls == calls && calls.length == 1, 'redefined bytesize observes the materialized receiver once')
    end
    String.class_eval { private :bytesize }
    compare(original, :staged_bytesize, 'title', 'body')
    compare(original, :flat_bytesize, 'title', 'body')
    String.class_eval { protected :bytesize }
    compare(original, :staged_bytesize, 'title', 'body')
    compare(original, :direct_bytesize, 'value')
  ensure
    String.define_method(:bytesize, saved_bytesize)
    String.class_eval { public :bytesize }
  end
  # A conversion can change the consumer method after the entry guard failed.
  begin
    converter = Object.new
    converter.define_singleton_method(:to_s) do
      String.define_method(:bytesize) { saved_bytesize.bind_call(self) + 100 }
      'body'
    end
    expected = original.flat_bytesize('title', converter)
    String.define_method(:bytesize, saved_bytesize)
    actual = TumblerNative.flat_bytesize('title', converter)
    assert(expected == actual && actual == 125, 'consumer dispatch observes redefinition during conversion')
  ensure
    String.define_method(:bytesize, saved_bytesize)
  end
end
