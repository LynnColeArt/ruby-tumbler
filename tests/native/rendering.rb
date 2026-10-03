# frozen_string_literal: true

def verify_rendering(original)
  values = ['', 'name', 'é世界', "\0\xff".b, 'x' * 4096, nil, false, 42, :hello]
  values.each do |value|
    %i[only_interpolate interpolate_assignment].each { |name| compare_strings(original, name, value) }
    compare_strings(original, :interpolate_loop, value, 3)
    compare_strings(original, :render_card, value, 'body', 'footer')
    compare_strings(original, :interpolate_card, value, 'body', 'footer')
  end
  encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE Shift_JIS ISO-8859-1 ISO-2022-JP]
  random = Random.new(12345)
  300.times do
    parts = 2.times.map { random.bytes(random.rand(0..25)).force_encoding(encodings.sample(random: random)) }
    compare_strings(original, :two_interpolate, *parts)
    compare_strings(original, :only_interpolate, parts.first)
    compare_strings(original, :interpolate_card, *parts, '')
    compare_strings(original, :render_card, *parts, '')
  end
  Encoding.list.each do |encoding|
    ['', 'abc'].each { |text| compare_strings(original, :only_interpolate, text.dup.force_encoding(encoding)) }
  end
  compare_strings(original, :frozen_text)
  compare_strings(original, :static_interpolation)
  compare_strings(original, :empty_interpolation)
  values.each { |value| compare_strings(original, :heredoc_interpolation, value) }
  compare_strings(original, :literal_branch, true)
  compare_strings(original, :literal_branch, false)
  assert(TumblerNative.frozen_text.equal?(TumblerNative.frozen_text_again), 'frozen literals intern across occurrences')
  assert(TumblerNative.frozen_text.equal?(original.frozen_text), 'frozen literals share CRuby interned identity')
  assert(!TumblerNative.only_interpolate('value').frozen?, 'interpolated output remains mutable')
  shared = +'before'
  converter = Object.new
  converter.define_singleton_method(:to_s) { shared.replace('after'); GC.start; GC.compact; '!'; }
  expected = original.two_interpolate(shared, converter)
  shared.replace('before')
  actual = TumblerNative.two_interpolate(shared, converter)
  assert(expected == actual && actual == 'after!', 'later conversion mutates earlier live String before join')

  log = []
  convert = lambda do |name, text|
    object = Object.new
    object.define_singleton_method(:to_s) { log << name; text }
    object
  end
  # Even incompatible encodings must not raise until every conversion has run.
  first = convert.call(:first, 'é')
  second = convert.call(:second, 'ä'.encode('ISO-8859-1'))
  third = convert.call(:third, 'end')
  expected = string_outcome { original.interpolate_card(first, second, third) }
  assert(log == %i[first second third], 'Ruby conversion order')
  log.clear
  actual = string_outcome { TumblerNative.interpolate_card(first, second, third) }
  assert(expected == actual && log == %i[first second third], 'conversion order before encoding failure')

  bad = Object.new
  bad.define_singleton_method(:to_s) { 123 }
  compare_strings(original, :only_interpolate, bad)
  private_type = Class.new do
    private
    def to_s
      'private conversion'
    end
  end
  compare_strings(original, :only_interpolate, private_type.new)
  missing_type = Class.new do
    undef_method :to_s
    def method_missing(name, *args)
      return 'missing conversion' if name == :to_s
      super
    end
  end
  compare_strings(original, :only_interpolate, missing_type.new)
  raising = Object.new
  raising.define_singleton_method(:to_s) { raise 'conversion failed' }
  10.times { compare_strings(original, :interpolate_card, 'prefix', raising, 'tail') }
  GC.start
  compare_strings(original, :interpolate_card, 'after', 'exception', 'cleanup')
  subclass = Class.new(String) do
    def to_s
      raise 'interpolation must bypass String conversion'
    end
  end
  compare_strings(original, :interpolate_card, subclass.new('string subclass'), 'body', 'footer')
  singleton = +'string singleton'
  singleton.define_singleton_method(:to_s) { raise 'must not be called' }
  compare_strings(original, :interpolate_card, singleton, 'body', 'footer')
  with_ivar = +'input'
  with_ivar.instance_variable_set(:@secret, true)
  assert(TumblerNative.only_interpolate(with_ivar).instance_variables.empty?, 'interpolation does not copy input ivars')
  a = TumblerNative.render_card('title', 'body', 'footer')
  b = TumblerNative.render_card('title', 'body', 'footer')
  assert(!a.equal?(b) && !a.frozen?, 'render outputs are fresh and mutable')
  a.clear
  assert(!b.empty?, 'render outputs have independent storage')

  # A fused literal template removes five intermediate outputs per call.
  inputs = %w[title body footer]
  ruby_call, native_call = original.method(:render_card), TumblerNative.method(:render_card)
  10.times { ruby_call.call(*inputs); native_call.call(*inputs) }
  begin
    GC.start
    GC.disable
    before = GC.stat(:total_allocated_objects)
    100.times { ruby_call.call(*inputs) }
    ruby_allocations = GC.stat(:total_allocated_objects) - before
    before = GC.stat(:total_allocated_objects)
    100.times { native_call.call(*inputs) }
    native_allocations = GC.stat(:total_allocated_objects) - before
    assert(ruby_allocations - native_allocations >= 500, 'literal renderer removes five allocations per call')
  ensure
    GC.enable
  end

  old_compact = GC.auto_compact
  begin
    GC.auto_compact = true
    GC.stress = true
    3.times do
      compare_strings(original, :render_card, +'é', +'body', +'footer')
      compare_strings(original, :interpolate_card, subclass.new('é'), +'body', +'footer')
      compare_strings(original, :interpolate_loop, private_type.new, 2)
    end
  ensure
    GC.stress = false
    GC.auto_compact = old_compact
  end
  manifest = JSON.parse(File.read(File.join(ROOT, 'build/native-tests/manifest.json')))
  paths = manifest.fetch('string_concat_paths').to_h { |path| [path.fetch('name'), path] }
  assert(paths.fetch('render_card').fetch('parts') == 7, 'literal renderer has fused variant')
  assert(paths.fetch('interpolate_card').fetch('kind') == 'interpolation', 'interpolated renderer has fused variant')
  assert(!paths.key?('interpolate_assignment'), 'effectful interpolation remains conservative')

  # Compile a separate false-magic-comment source: mutable literals must be fresh.
  output = File.join(ROOT, 'build/mutable-literal-tests')
  FileUtils.mkdir_p(output)
  path = File.join(output, 'input.rb')
  source = "# frozen_string_literal: false\ndef mutable_text; \"abc\\0é\"; end\ndef mutable_render(x); 'a' + x + 'z'; end\ndef mutable_interpolate(x); \"#{'#{x}'}\"; end\n"
  File.write(path, source)
  Tumbler::Build.new.compile(path, output)
  require File.join(output, 'tumbler_native.so')
  ruby_mutable = Object.new.extend(Module.new { module_eval(source, path) })
  compare_strings(ruby_mutable, :mutable_text)
  compare_strings(ruby_mutable, :mutable_render, 'b')
  values.each { |value| compare_strings(ruby_mutable, :mutable_interpolate, value) }
  first, second = TumblerNative.mutable_text, TumblerNative.mutable_text
  assert(!first.frozen? && !first.equal?(second), 'mutable literals are fresh')
  first.replace('changed')
  assert(TumblerNative.mutable_text == second, 'mutable literals do not modify pool')

  # Validate non-UTF-8 source bytes and Unicode escape encoding overrides.
  output = File.join(ROOT, 'build/encoded-literal-tests')
  FileUtils.mkdir_p(output)
  path = File.join(output, 'input.rb')
  source = "# encoding: ISO-8859-1\n# frozen_string_literal: true\ndef encoded_text; \"\xe9\"; end\ndef unicode_text; \"\\u00e9\"; end\ndef encoded_interpolate(x); \"#{'#{x}'}\"; end\n".b
  File.binwrite(path, source)
  Tumbler::Build.new.compile(path, output)
  require File.join(output, 'tumbler_native.so')
  ruby_encoded = Object.new.extend(Module.new { module_eval(source, path) })
  %i[encoded_text unicode_text].each { |name| compare_strings(ruby_encoded, name) }
  values.each { |value| compare_strings(ruby_encoded, :encoded_interpolate, value) }

  # Omitted magic comment creates chilled literals in the pinned Ruby. Reject
  # explicitly rather than quietly emitting mutable/frozen semantics.
  File.write(path, 'def chilled_text; "abc"; end')
  begin
    Tumbler::Frontend.new(path).compile
    raise 'FAIL: accepted chilled literal'
  rescue Tumbler::Unsupported => error
    assert(error.message.include?('chilled literals'), 'chilled literal diagnostic')
  end
  File.write(path, "# frozen_string_literal: true\ndef too_many(x); \"#{'#{x}' * 65}\"; end")
  begin
    Tumbler::Frontend.new(path).compile
    raise 'FAIL: accepted oversized interpolation'
  rescue Tumbler::Unsupported => error
    assert(error.message.include?('64 pieces'), 'interpolation size diagnostic')
  end
  ruby_mutable
end

def verify_rendering_operators(original, ruby_mutable)
  # Mutating String#+ invalidates fusion; interpolation remains independent of +.
  saved_plus = String.instance_method(:+)
  calls = []
  begin
    String.define_method(:+) do |other|
      calls << [frozen?, other]
      saved_plus.bind_call(self, other).concat('!')
    end
    expected = original.render_card('title', 'body', 'footer')
    expected_calls = calls.dup
    calls.clear
    actual = TumblerNative.render_card('title', 'body', 'footer')
    assert(expected == actual && expected_calls == calls && calls.length == 6,
           'literal renderer preserves operator effects and literal frozen state')
    compare_strings(original, :interpolate_card, 'title', 'body', 'footer')
    compare_strings(ruby_mutable, :mutable_render, 'b')
    String.class_eval { private :+ }
    compare_strings(original, :render_card, 'title', 'body', 'footer')
    compare_strings(original, :interpolate_card, 'title', 'body', 'footer')
  ensure
    String.define_method(:+, saved_plus)
    String.class_eval { public :+ }
  end
end
