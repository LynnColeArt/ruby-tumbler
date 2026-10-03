# frozen_string_literal: true

def string_outcome
  value = yield
  if value.is_a?(String)
    [:string, value.bytes, value.encoding.name, value.valid_encoding?, value.ascii_only?, value.frozen?, value.class]
  else
    [:value, value]
  end
rescue StandardError => error
  [:error, error.class, error.is_a?(NoMethodError) ? [error.name, error.args] : error.message]
end

def compare_strings(original, name, *parts)
  before = parts.select { |part| part.is_a?(String) }.map { |part| [part.bytes, part.encoding, part.frozen?] }
  expected = string_outcome { original.public_send(name, *parts) }
  actual = string_outcome { TumblerNative.public_send(name, *parts) }
  assert(expected == actual, "string semantics: #{name}, #{parts.map(&:class)}: #{expected.inspect} != #{actual.inspect}")
  after = parts.select { |part| part.is_a?(String) }.map { |part| [part.bytes, part.encoding, part.frozen?] }
  assert(before == after, "string inputs were not mutated")
end

def verify_strings(original)
  values = ["", "a", "é", "世界", "a\0b", "x" * 22, "x" * 23, "x" * 100, "x" * 4096]
  values.product(values, values).each { |parts| compare_strings(original, :assemble, *parts) }
  Encoding.list.each do |encoding|
    begin
      parts = ["", "abc", "xyz"].map { |value| value.encode(encoding) }
    rescue Encoding::ConverterNotFoundError, Encoding::UndefinedConversionError
      next
    end
    compare_strings(original, :assemble, *parts)
    compare_strings(original, :assemble, *parts.reverse)
  end
  random = Random.new(20261002)
  encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE Shift_JIS]
  250.times do
    parts = 3.times.map do
      random.bytes(random.rand(0..30)).force_encoding(encodings.sample(random: random))
    end
    compare_strings(original, :assemble, *parts)
  end
  compare_strings(original, :assemble, "\xc3".b.force_encoding("UTF-8"), "\xa9".b.force_encoding("UTF-8"), "!")
  compare_strings(original, :assemble, "é", "ä".encode("ISO-8859-1"), "x")
  compare_strings(original, :assemble, "a", "b".b, "c".encode("US-ASCII"))
  compare_strings(original, :assemble, "a".dup.force_encoding("ISO-2022-JP"), "b".dup.force_encoding("ISO-2022-JP"), "c".dup.force_encoding("ISO-2022-JP"))
  [[nil, "b", "c"], ["a", nil, "c"], ["a", "b", nil], [1, 2, 3], ["a", 2, 3]].each do |parts|
    compare_strings(original, :assemble, *parts)
  end
  compare_strings(original, :assemble_four, "a", "é", "c", "d")
  compare_strings(original, :right_join, "a", "b", "c")
  compare_strings(original, :reassigned_join, "a", "b", "c")
  compare_strings(original, :evaluate_left_first, "a", "b")
  shared = "same".freeze
  compare_strings(original, :assemble, shared, shared, shared)
  compare_strings(original, :repeated, shared, "suffix".freeze)
  first = TumblerNative.assemble(shared, shared, shared)
  second = TumblerNative.assemble(shared, shared, shared)
  assert(!first.equal?(second) && !first.equal?(shared) && !first.frozen?, "fresh mutable output")
  first.setbyte(0, 88)
  assert(shared == "same" && second == "samesamesame", "output storage does not alias input or another result")

  # Verify the allocation objective independently of the performance harness.
  original_call = original.method(:assemble)
  native_call = TumblerNative.method(:assemble)
  parts = ["pre", "value", "tail"]
  10.times { original_call.call(*parts); native_call.call(*parts) }
  begin
    GC.start
    GC.disable
    before = GC.stat(:total_allocated_objects)
    100.times { original_call.call(*parts) }
    original_allocations = GC.stat(:total_allocated_objects) - before
    before = GC.stat(:total_allocated_objects)
    100.times { native_call.call(*parts) }
    native_allocations = GC.stat(:total_allocated_objects) - before
    assert(original_allocations - native_allocations >= 100, "one intermediate allocation removed per call")
  ensure
    GC.enable
  end

  with_ivar = +"ivar"
  with_ivar.instance_variable_set(:@owner, Object.new)
  compare_strings(original, :assemble, with_ivar, "value", "tail")
  assert(TumblerNative.assemble(with_ivar, "value", "tail").instance_variables.empty?, "input ivars are not copied")

  subclass = Class.new(String)
  compare_strings(original, :assemble, subclass.new("a"), "b", "c")
  special = +"a"
  calls = []
  special.define_singleton_method(:+) { |other| calls << other; "override" }
  compare_strings(original, :assemble, special, "b", "c")
  assert(calls.length == 2, "singleton operator called once in each execution")

  # Coercion can mutate a later argument; the fallback must retain evaluation order.
  converter_type = Class.new do
    attr_reader :calls
    def initialize(suffix)
      @suffix, @calls = suffix, 0
    end
    def to_str
      @calls += 1
      @suffix.replace("changed")
      GC.start
      GC.compact
      "b"
    end
  end
  observed = [original, TumblerNative].map do |implementation|
    suffix = +"c"
    converter = converter_type.new(suffix)
    value = implementation.assemble("a", converter, suffix)
    [value, converter.calls, suffix]
  end
  assert(observed == [["abchanged", 1, "changed"], ["abchanged", 1, "changed"]], "coercion timing and mutation")

  bad_converter = Class.new { def to_str; raise "first coercion failed"; end }.new
  compare_strings(original, :assemble, "a", bad_converter, nil)
  auto_compact = GC.auto_compact
  begin
    GC.auto_compact = true
    GC.stress = true
    5.times do
      compare_strings(original, :assemble, +"fresh", +"世界", +"tail")
      compare_strings(original, :assemble, +"", +"", +"")
      compare_strings(original, :retain, +"heap", +"operand")
    end
  ensure
    GC.stress = false
    GC.auto_compact = auto_compact
  end
  GC.verify_compaction_references(double_heap: true, toward: :empty)
  compare_strings(original, :assemble, "after", "collection", "works")

  manifest = JSON.parse(File.read(File.join(ROOT, "build/native-tests/manifest.json")))
  variants = manifest["string_concat_paths"].map { |variant| variant["name"] }
  assert(variants.include?("assemble"), "read-only left-associated chain has a string variant")
  assert(!variants.include?("right_join") && !variants.include?("reassigned_join"), "association and side-effect boundaries")

  saved_plus = String.instance_method(:+)
  begin
    String.define_method(:+) { |other| saved_plus.bind_call(self, other).upcase }
    compare_strings(original, :assemble, "a", "b", "c")
  ensure
    String.define_method(:+, saved_plus)
  end
  begin
    String.class_eval { private :+ }
    compare_strings(original, :assemble, "a", "b", "c")
  ensure
    String.class_eval { public :+ }
  end
  begin
    String.class_eval { protected :+ }
    compare_strings(original, :assemble, "a", "b", "c")
  ensure
    String.class_eval { public :+ }
  end
end
