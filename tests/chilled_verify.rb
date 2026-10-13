# frozen_string_literal: true
require 'json'
require_relative 'chilled_fixture'
require_relative '../compiler/class_loader'

info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: File.expand_path('chilled_fixture.rb', __dir__))
receiver = ChilledFixture.new
checks = 0
warnings = []
original_warn = Warning.method(:warn)
Warning.define_singleton_method(:warn) { |message, **options| warnings << [message, options] }
Warning[:deprecated] = true
capture = ->(&block) do
  warnings.clear
  value = block.call
  [value, warnings.dup]
rescue => error
  [[error.class.name, error.message], warnings.dup]
end
begin
  %w[literal long_literal binary unicode].each do |name|
    original = info[:originals].fetch(name)
    expected = original.bind_call(receiver)
    actual = receiver.public_send(name)
    raise "literal mismatch: #{name}" unless [actual.bytes, actual.encoding, actual.frozen?] == [expected.bytes, expected.encoding, expected.frozen?]
    raise 'chilled literal identity reused' if actual.equal?(receiver.public_send(name))
    # Mutate both on the same source line, preserving the warning's use location.
    observations = [expected, actual].map { |string| capture.call { string << '!'; string << '?'; string } }
    raise "warning/thaw mismatch: #{observations.inspect}" unless observations[0] == observations[1]
    raise 'mutation did not warn once' unless observations[0][1].length == 1
    checks += 3
    %i[dup clone].each do |copy|
      observations = [original.bind_call(receiver), receiver.public_send(name)].map { |string| capture.call { string.public_send(copy) << '!' } }
      raise 'copy changed chilled state' unless observations[0] == observations[1]
      checks += 1
    end
  end
  observations = [info[:originals].fetch('mutate').bind(receiver), receiver.method(:mutate)].map do |method|
    Warning[:deprecated] = false
    argument = Object.new
    argument.define_singleton_method(:to_str) { Warning[:deprecated] = true; '!' }
    capture.call { method.call(argument) }
  end
  raise 'conversion warning location changed' unless observations[0] == observations[1]
  checks += 1
  %w[mutate mutate_argument].each do |name|
    original = info[:originals].fetch(name)
    observations = [original.bind(receiver), receiver.method(name)].map do |method|
      value = info[:originals].fetch('literal').bind_call(receiver)
      args = name == 'mutate' ? ['!'] : [value, '!']
      capture.call { method.call(*args) }
    end
    raise "source-mapped warning mismatch: #{observations.inspect}" unless observations[0] == observations[1]
    checks += 1
  end
  [nil, false, 0, 1, 2, 10, -1, 2**100].each do |count|
    original = info[:originals].fetch('repeat')
    expected = capture.call { original.bind_call(receiver, count) }
    actual = capture.call { receiver.repeat(count) }
    raise "repeat mismatch: #{count.inspect}" unless expected == actual
    checks += 1
  end
  65.times do |count|
    expected = info[:originals].fetch('repeat').bind_call(receiver, count)
    actual = receiver.repeat(count)
    raise 'repetition bytes or freshness changed' unless actual == expected && !actual.frozen? && !actual.equal?(receiver.repeat(count))
    observations = [expected, actual].map { |string| capture.call { string << '!' } }
    raise 'repetition result is chilled' unless observations.all? { |row| row[1].empty? }
    receiver.instance_variable_set(:@indents, count)
    raise 'ivar repetition differs' unless receiver.indent == info[:originals].fetch('indent').bind_call(receiver)
    checks += 3
  end
  GC.stress = true
  3.times { raise 'GC-stressed repetition' unless receiver.repeat(7) == '              ' }
  GC.stress = false
  checks += 3

  multiply = String.instance_method(:*)
  begin
    before = TumblerClassNative.stats[:literal_repeats]
    String.define_method(:*) { |count| [self, count] }
    first, second = receiver.repeat(3), receiver.repeat(3)
    raise 'override lost the real fresh receiver' unless first[0] == '  ' && first[1] == 3 && !first[0].frozen? && !first[0].equal?(second[0])
    raise 'override incorrectly specialized' unless TumblerClassNative.stats[:literal_repeats] == before
    String.define_method(:*, multiply)
    String.send(:private, :*)
    expected = capture.call { info[:originals].fetch('repeat').bind_call(receiver, 3) }
    actual = capture.call { receiver.repeat(3) }
    raise 'private multiplication differs' unless expected == actual
    String.send(:public, :*)

    # Conversion changes the operator after the current implementation has
    # already been selected. Re-evaluating/restarting the send would be wrong.
    observations = [info[:originals].fetch('repeat').bind(receiver), receiver.method(:repeat)].map do |method|
      String.define_method(:*, multiply)
      argument = Object.new
      argument.define_singleton_method(:to_int) { String.define_method(:*) { |n| "changed:#{n}" }; 3 }
      [method.call(argument), method.call(3)]
    end
    raise 'conversion dispatch/effects replayed' unless observations[0] == observations[1]
    checks += 4
  ensure
    String.define_method(:*, multiply)
    String.send(:public, :*)
  end

  before = TumblerClassNative.stats[:literal_repeats]
  raise 'eligible repetition never executed' if ARGV[1] == 'repeat' && before == 0
  observations = [info[:originals].fetch('repeat').bind(receiver), receiver.method(:repeat)].map do |method|
    seen = []
    trace = TracePoint.new(:c_call) do |event|
      if event.defined_class == String && event.method_id == :*
        seen << [event.self.bytes, event.self.frozen?]
        event.self << '@'
      end
    end
    value = trace.enable { method.call(3) }
    [value, seen]
  end
  raise 'tracing observed an eliminated or pooled receiver' unless observations[0] == observations[1]
  receiver.repeat(3)
  raise 'tracing history did not disable repetition' unless TumblerClassNative.stats[:literal_repeats] == before
  checks += 2
  GC.verify_compaction_references(double_heap: true, toward: :empty)
  raise 'literal pool moved incorrectly' unless receiver.literal == 'small'
  puts JSON.generate(checks: checks + 1, ruby: RUBY_DESCRIPTION, stats: TumblerClassNative.stats)
ensure
  GC.stress = false
  Warning.define_singleton_method(:warn, original_warn)
end
