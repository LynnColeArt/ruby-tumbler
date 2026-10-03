# frozen_string_literal: true

require_relative "../../compiler/tumbler"
require "timeout"

ROOT = File.expand_path("../..", __dir__)
output = File.join(ROOT, "build/native-tests")
FileUtils.mkdir_p(output)
source = File.join(output, "input.rb")
File.write(source, "# frozen_string_literal: true\n" + File.read(File.join(ROOT, "examples/arithmetic.rb")) +
                   "\n" + File.read(File.join(ROOT, "examples/strings.rb")) +
                   "\n" + File.read(File.join(ROOT, "examples/rendering.rb")) +
                   "\n" + File.read(File.join(ROOT, "experiments/materialization.rb")) +
                   "\n" + File.read(File.join(ROOT, "experiments/bytesize.rb")) +
                   "\n" + File.read(File.join(ROOT, "experiments/request_kernels.rb")) +
                   "\n" + File.read(File.join(__dir__, "scalar-fixtures.rb")) +
                   "\n" + File.read(File.join(__dir__, "bytesize-fixtures.rb")) +
                   "\n" + File.read(File.join(__dir__, "deferred-fixtures.rb")) +
                   "\n" + File.read(File.join(__dir__, "rendering-fixtures.rb")) +
                   "\n" + File.read(File.join(__dir__, "fixtures.rb")))
Tumbler::Build.new.compile(source, output)
require File.join(output, "tumbler_native.so")
original_module = Module.new
original_module.module_eval(File.read(source), source)
original = Object.new.extend(original_module)
$checks = []

def assert(condition, description)
  raise "FAIL: #{description}" unless condition
  $checks << description
end

def outcome
  [:value, yield]
rescue StandardError => error
  details = if error.is_a?(NoMethodError)
    [error.name, error.args]
  elsif error.is_a?(ArgumentError)
    # Ruby and C entry points share arity validation; locations are intentionally separate.
    error.message
  else
    error.message
  end
  [:error, error.class, details]
end

def compare(original, name, *arguments)
  ruby = outcome { original.public_send(name, *arguments) }
  native = outcome { TumblerNative.public_send(name, *arguments) }
  assert(ruby == native, "#{name}(#{arguments.inspect}): #{ruby.inspect} != #{native.inspect}")
end

# These allocation checks run before Integer method mutation invalidates guards.
require_relative "scalar"
verify_scalar_strings(original)
verify_scalar_guards

boundaries = [-2**100, -2**63, -2**62, -1, 0, 1, 2**62 - 1, 2**62, 2**63 - 1, 2**100]
boundaries.product(boundaries).each do |left, right|
  %i[add multiply compare].each { |name| compare(original, name, left, right) }
end
random = Random.new(1729)
200.times do
  left, right = random.rand(-100000..100000), random.rand(-100000..100000)
  compare(original, :add, left, right)
  compare(original, :multiply, left, right)
  compare(original, :branch, left)
end
[-20, 0, 1, 2, 10, 1000, 1023, 1024, 1025, 3000, 3.5].each do |limit|
  compare(original, :sum_to, limit)
  compare(original, :loop_result, limit)
end
[-2**100, -2**63, -2**62, 0, 2**62].each { |value| compare(original, :branch, value) }
[[nil, 1], ["abc", 1], [1, nil], [1, "abc"], [1.5, 2.5], ["a", "b"]].each do |args|
  compare(original, :add, *args)
end
compare(original, :add, 1)
compare(original, :add, 1, 2, 3)
compare(original, :evaluate_left_first, 7, 3)
[-5, 0, 5].each { |value| compare(original, :boolean_local, value) }
compare(original, :nil_local)
compare(original, :change_type, 10)
[0, 1, 3].each { |limit| compare(original, :maybe_assigned, limit) }
[[1, 1], [10, 10], [32, 32]].each { |args| compare(original, :nested_loop, *args) }
[nil, false, true, 0, "", Object.new].each do |value|
  compare(original, :truth, value)
  compare(original, :conditional_local, value)
  assert(TumblerNative.identity(value).equal?(value), "identity preserved")
end

class Raises
  def +(other)
    raise "operator failed"
  end
end
100.times do
  compare(original, :add, Raises.new, 1)
  GC.start
end
GC.compact
assert(TumblerNative.add(2, 3) == 5, "cleanup after exceptions and collection")

class Recursive
  def +(other)
    TumblerNative.add(40, 2)
  end
end
compare(original, :add, Recursive.new, 1)

# Only native root slots retain the first newly allocated result across the second call.
class HeapValue
  attr_reader :value
  def initialize(value)
    @value = value
  end

  def +(other)
    GC.start
    GC.verify_compaction_references(double_heap: true, toward: :empty)
    HeapValue.new(@value + other.value)
  end

  def ==(other)
    other.is_a?(HeapValue) && @value == other.value
  end
end
10.times { compare(original, :retain, HeapValue.new(3), HeapValue.new(4)) }
begin
  GC.stress = true
  compare(original, :retain, HeapValue.new(10), HeapValue.new(20))
ensure
  GC.stress = false
end

saved_plus = Integer.instance_method(:+)
begin
  Integer.define_method(:+) { |other| saved_plus.bind_call(self, other) - 1 }
  compare(original, :add, 8, 3)
  compare(original, :sum_to, 0) # Avoid a loop whose redefined increment would never advance.
ensure
  Integer.define_method(:+, saved_plus)
end
begin
  Integer.class_eval { alias_method :+, :- }
  compare(original, :add, 8, 3)
ensure
  Integer.define_method(:+, saved_plus)
end
begin
  Integer.class_eval { private :+ }
  compare(original, :add, 8, 3)
ensure
  Integer.class_eval { public :+ }
end
begin
  Integer.class_eval { protected :+ }
  compare(original, :add, 8, 3)
ensure
  Integer.class_eval { public :+ }
end

class ChangesOperator
  def initialize(saved)
    @saved = saved
  end

  def +(other)
    saved = @saved
    Integer.define_method(:+) { |value| saved.bind_call(self, value) - 5 }
    10
  end
end
begin
  expected = original.chained(ChangesOperator.new(saved_plus), 0)
  Integer.define_method(:+, saved_plus)
  actual = TumblerNative.chained(ChangesOperator.new(saved_plus), 0)
  assert(expected == actual && actual == 6, "redefinition between operations")
ensure
  Integer.define_method(:+, saved_plus)
end

class PrivateOperator
  private
  def +(other)
    99
  end
end
compare(original, :add, PrivateOperator.new, 0)

# An unbounded native loop must cooperate with Ruby interrupts, including cleanup.
begin
  Timeout.timeout(0.05) { TumblerNative.sum_to(2**62 - 1) }
  raise "FAIL: native loop ignored interruption"
rescue Timeout::Error
  assert(true, "native loop interrupted")
end
GC.start
assert(TumblerNative.add(1, 2) == 3, "cleanup after interrupt")

unsupported = {
  "general receiver call" => "def bad(x); x.some_method; end",
  "bytesize arguments" => "def bad(x); x.bytesize(1); end",
  "bytesize block" => "def bad(x); x.bytesize { 1 }; end",
  "bytesize safe navigation" => "def bad(x); x&.bytesize; end",
  "eval" => "def bad(x); eval(x); end",
  "optional parameter" => "def bad(x = 1); x; end",
  "outer scope" => "using Something\ndef bad(x); x + 1; end",
  "large literal" => "def bad; #{2**100}; end",
  "heap literal identity" => "def bad; #{2**62}; end",
  "block" => "def bad(x); x.map { |v| v }; end",
  "post-test loop" => "def bad(x); begin; x = x - 1; end while x > 0; end",
  "syntax error" => "def bad("
}
unsupported.each do |description, text|
  path = File.join(output, "unsupported.rb")
  File.write(path, text)
  begin
    Tumbler::Frontend.new(path).compile
    raise "FAIL: accepted #{description}"
  rescue Tumbler::Unsupported => error
    assert(error.message.include?(path), "diagnostic for #{description}")
  end
end

assert(File.read(File.join(output, "optimized.ll")).include?("llvm.smul.with.overflow"),
       "LLVM includes checked native multiplication")
manifest = JSON.parse(File.read(File.join(output, "manifest.json")))
assert(manifest["integer_fast_paths"].include?("sum_to"), "integer loop has a native variant")
assert(!manifest["integer_fast_paths"].include?("maybe_assigned"), "possibly uninitialized local excludes native variant")
assert(!manifest["integer_fast_paths"].include?("change_type"), "changing local type excludes native variant")
require_relative "strings"
require_relative "rendering"
require_relative "deferred"
require_relative "bytesize"
# Allocation checks precede global String method changes, which permanently
# disable CRuby's basic-operator optimization flag even after restoration.
mutable_original = verify_rendering(original)
verify_deferred(original)
verify_bytesize(original)
verify_strings(original)
verify_rendering_operators(original, mutable_original)
verify_deferred_operators(original)
verify_bytesize_operators(original)
verify_scalar_operators(original)
puts "PASS: #{$checks.length} differential and boundary checks"
