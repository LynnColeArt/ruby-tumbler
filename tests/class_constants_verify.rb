# frozen_string_literal: true
require 'json'
require '/tumbler/tests/class_constants_fixture'
require '/tumbler/compiler/class_loader'
klass = ConstantFixtureScope::Child
source = '/tumbler/tests/class_constants_fixture.rb'
info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: source)
stats = TumblerClassNative.method(:stats)
checks = 0
assert = ->(condition, label) { raise label unless condition; checks += 1 }
outcome = ->(&block) do
  [:ok, block.call]
rescue StandardError => error
  [:error, error.class, error.message.lines.first.chomp,
   error.respond_to?(:name) ? error.name : nil,
   error.respond_to?(:receiver) ? (begin error.receiver; rescue ArgumentError; nil; end) : nil]
end
instance = klass.new
compare = ->(name, receiver = instance) do
  expected = outcome.call { info[:originals].fetch(name.to_s).bind_call(receiver) }
  actual = outcome.call { receiver.public_send(name) }
  assert.call(actual == expected, "#{name}: #{actual.inspect} != #{expected.inspect}")
  if expected[0] == :ok && !expected[1].is_a?(Array)
    assert.call(actual[1].equal?(expected[1]), 'constant identity')
  end
end
%i[own inherited outer qualified rooted private_local private_path unknown repeated].each { |name| compare.call(name) }
before = stats.call
instance.own
after = stats.call
mode = info[:manifest].fetch('lexical_constants') ? :lexical_calls : :context_calls
assert.call(after[mode] - before[mode] == 1, 'constant path active')
%i[dynamic literal_self namespace_call].each do |name|
  assert.call(klass.instance_method(name).source_location, 'dynamic path stays in Ruby')
end
assert.call(instance.dynamic(ConstantFixtureScope::Path).equal?(ConstantFixtureScope::Path::PUBLIC), 'local receiver lookup preserved')
assert.call(outcome.call { instance.literal_self }[1] == TypeError, 'literal self not replaced by class self')
instance.define_singleton_method(:namespace) { ConstantFixtureScope::Path }
assert.call(instance.namespace_call.equal?(ConstantFixtureScope::Path::PUBLIC), 'dynamic namespace call')
subclass = Class.new(klass)
subclass.const_set(:LOCAL, :subclass_shadow)
compare.call(:own, subclass.new)
instance.singleton_class.const_set(:LOCAL, :singleton_shadow)
compare.call(:own)
klass.send(:remove_const, :LOCAL)
replacement = Object.new
klass.const_set(:LOCAL, replacement)
compare.call(:own)
compare.call(:repeated)
ConstantFixtureScope.send(:remove_const, :OUTER)
ConstantFixtureScope.const_set(:OUTER, :changed_outer)
compare.call(:outer)
compare.call(:rooted)
ConstantFixtureScope::Path.send(:remove_const, :PUBLIC)
ConstantFixtureScope::Path.const_set(:PUBLIC, :changed_path)
compare.call(:qualified)
ConstantFixtureScope::Path.send(:public_constant, :PRIVATE)
compare.call(:private_path)
ConstantFixtureScope::Path.send(:private_constant, :PRIVATE)
compare.call(:private_path)
klass.send(:remove_const, :LOCAL)
included = Module.new
included.const_set(:LOCAL, :included)
klass.include(included)
compare.call(:own)
prepended = Module.new
prepended.const_set(:LOCAL, :prepended)
klass.prepend(prepended)
compare.call(:own)
# Preserve warning callbacks and their effects; compare each from equivalent state.
warnings = []
original_warning = Warning.method(:warn)
Warning.define_singleton_method(:warn) { |message, **| warnings << message.lines.first }
verbosity = $VERBOSE
deprecated = Warning[:deprecated]
Warning[:deprecated] = true
$VERBOSE = true
klass.const_set(:LOCAL, :deprecated)
klass.deprecate_constant(:LOCAL)
warnings.clear
expected = info[:originals]['own'].bind_call(instance)
expected_warnings = warnings.dup
warnings.clear
actual = instance.own
assert.call(actual == expected && !warnings.empty? && warnings == expected_warnings, "deprecated warning retained: #{expected_warnings.inspect} / #{warnings.inspect}")
Warning.define_singleton_method(:warn, original_warning)
$VERBOSE = verbosity
Warning[:deprecated] = deprecated
# Autoload is executed at the original point, once per equivalent independent fork.
klass.send(:remove_const, :LOCAL)
autoload_path = '/tmp/tumbler-constant-autoload.rb'
File.write(autoload_path, "module ConstantFixtureScope; class Child; LOCAL = :autoloaded; end; end\n$constant_autoload_events << :load\n")
autoload_outcomes = %i[original native].map do |branch|
  reader, writer = IO.pipe
  pid = fork do
    reader.close
    $constant_autoload_events = []
    klass.autoload(:LOCAL, autoload_path)
    value = branch == :original ? info[:originals]['own'].bind_call(instance) : instance.own
    writer.write(Marshal.dump([value, $constant_autoload_events]))
    writer.close
    exit! 0
  end
  writer.close
  value = Marshal.load(reader.read)
  reader.close
  Process.wait(pid)
  assert.call($?.success?, 'autoload child')
  value
end
assert.call(autoload_outcomes == [[:autoloaded, [:load]], [:autoloaded, [:load]]], 'autoload timing and effect count')
# Replacement of a lexical namespace binding must not retarget an installed
# method's captured CREF. Qualified paths, however, use the live nested binding.
pid = fork do
  old_class = ConstantFixtureScope.send(:remove_const, :Child)
  ConstantFixtureScope.const_set(:Child, Class.new)
  assert.call(old_class == klass, 'original lexical class retained')
  compare.call(:own)
  old_path = ConstantFixtureScope.send(:remove_const, :Path)
  replacement_path = Module.new
  replacement_path.const_set(:PUBLIC, :new_namespace)
  ConstantFixtureScope.const_set(:Path, replacement_path)
  compare.call(:qualified)
  exit! 0
end
Process.wait(pid)
assert.call($?.success?, 'namespace replacement differential')
# Missing lookup dispatches to the lexical owner, including on subclass receivers.
events = []
klass.define_singleton_method(:const_missing) { |name| events << [self, name]; :from_missing }
events.clear
expected = info[:originals]['unknown'].bind_call(subclass.new)
expected_events = events.dup
events.clear
actual = subclass.new.unknown
assert.call(actual == expected && events == expected_events && events == [[klass, :UNKNOWN]], 'lexical const_missing owner')
klass.define_singleton_method(:const_missing) { |name| raise NameError, "custom missing #{name}" }
compare.call(:unknown)
klass.const_set(:LOCAL, replacement)
GC.stress = true
begin
  6.times { assert.call(instance.own.equal?(replacement), 'GC stress constant identity') }
ensure
  GC.stress = false
end
GC.compact
assert.call(instance.own.equal?(replacement), 'compacted constant identity')
original_call = Proc.instance_method(:call)
Proc.define_method(:call) { |*| raise 'internal constant execution must bypass Proc#call override' }
value = instance.own
Proc.define_method(:call, original_call)
assert.call(value.equal?(replacement), 'core Proc override cannot intercept')
puts JSON.generate(checks: checks, lexical: info[:manifest]['lexical_constants'], stats: stats.call,
                   compiled: info[:manifest]['methods'].map { |m| m['name'] }, rejected: info[:manifest]['rejected'])
