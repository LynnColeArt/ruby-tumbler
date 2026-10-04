# frozen_string_literal: true
require 'json'
require 'weakref'
require_relative 'string_sink_fixture'
require_relative '../compiler/class_loader'
directory, mode, probe = ARGV
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('string_sink_fixture.rb', __dir__))
receiver = StringSinkFixture.new
originals = info.fetch(:originals)
checks = 0
assert = ->(value, label) { raise "FAIL #{label}" unless value; checks += 1 }
enabled = %w[native registered uncached].include?(mode)
outcome = lambda do |&operation|
  result = operation.call
  [:ok, result.class.name, result.b, result.encoding.name, result.frozen?]
rescue NoMethodError => error
  [:error, error.class.name, error.name, error.args]
rescue StandardError => error
  [:error, error.class.name, error.message]
end
compare = lambda do |method, factory|
  results = [false, true].map do |original|
    args, callback, seen = factory.call
    destination = args.first
    result = outcome.call do
      value = original ? originals.fetch(method.to_s).bind_call(receiver, callback, *args) : receiver.public_send(method, callback, *args)
      seen << [:identity, value.equal?(destination)]
      value
    end
    [result, seen, destination.b, destination.encoding.name, destination.frozen?]
  end
  assert.call(results[0] == results[1], "differential #{method}: #{results.inspect}")
end
if probe != 'normal'
  assert.call(receiver.row(->(_, _) {}, +'', 'x', 'y') == '[x](y)', 'initial result')
  changed = false
  callback = lambda do |output, _, seen|
    seen.push([:once, output.b])
    next if changed
    changed = true
    case probe
    when 'append'
      String.class_eval { alias_method :sink_original_append, :<<; def <<(part) = sink_original_append(part).sink_original_append('!') }
    when 'private' then String.send(:private, :<<)
    when 'plus'
      String.class_eval { alias_method :sink_original_plus, :+; def +(part) = sink_original_plus(part).sink_original_plus('!') }
    when 'plus-private' then String.send(:private, :+)
    else raise 'unknown probe'
    end
  end
  before = TumblerClassNative.stats
  compare.call(:row, -> { seen = []; [[+'prefix', +'x', +'y'], ->(output, input) { callback.call(output, input, seen) }, seen] })
  assert.call(TumblerClassNative.stats[:continuation_fallbacks] - before[:continuation_fallbacks] == 1, 'changed/public lookup rejected') if enabled
else
  ['', 'abc', 'é水', "a\0b", 'x' * 8192].each do |left|
    ['', 'z', 'Ω', 'y' * 4096].each do |right|
      %i[row snapshot dead single visible].each do |method|
        factory = -> { seen = []; [[+'before:', left.dup, right.dup].take(%i[single visible].include?(method) ? 2 : 3),
                     ->(output, input) { seen << [:once, output.b]; output.replace('changed:'); input.replace('new'); GC.start; GC.compact }, seen] }
        compare.call(method, factory)
      end
    end
  end
  random = Random.new(20261004)
  encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE ISO-8859-1]
  300.times do
    values = 3.times.map { random.bytes(random.rand(0..32)).force_encoding(encodings.sample(random: random)) }
    %i[row snapshot dead].each do |method|
      compare.call(method, -> { seen = []; [values.map(&:dup), ->(output, _) { seen << [:once, output.b] }, seen] })
    end
  end
  %i[freeze singleton subclass encoding shared alias invalid].each do |change|
    %i[row snapshot dead single visible].each do |method|
      compare.call(method, lambda do
        seen = []
        output, input, suffix = +'prefix:', +'x', +'y'
        output = Class.new(String).new(output) if change == :subclass
        shared = 'long' * 1000
        output = shared.dup if change == :shared
        input = output if change == :alias
        callback = lambda do |buffer, _|
          seen << [:once, buffer.b]
          case change
          when :freeze then buffer.freeze
          when :singleton then buffer.define_singleton_method(:<<) { |part| seen << [:append, part.b]; self.replace('override') }
          when :encoding then buffer.force_encoding('UTF-16LE')
          when :invalid then buffer.replace("\xff".b.force_encoding('UTF-8'))
          end
        end
        [[output, input, suffix].take(%i[single visible].include?(method) ? 2 : 3), callback, seen]
      end)
    end
  end
  compare.call(:alias_input, -> { seen = []; [[+'x', +'y'], ->(output, _) { seen << output.b; output.replace('new') }, seen] })
  %i[normal mutate raise throw].each do |kind|
    seen = []
    output = +'prefix:'
    object = Object.new
    object.define_singleton_method(:to_s) do
      seen << :conversion
      case kind
      when :mutate then output.replace('converted:')
      when :raise then raise 'conversion'
      when :throw then throw :done, :stopped
      end
      'custom'
    end
    output = +'prefix:'
    before = TumblerClassNative.stats
    actual = catch(:done) { outcome.call { receiver.row(->(_, _) { seen << :prefix }, output, object, 'y') } }
    log, bytes = seen.dup, output.dup
    seen.clear
    output = +'prefix:'
    expected = catch(:done) { outcome.call { originals.fetch('row').bind_call(receiver, ->(_, _) { seen << :prefix }, output, object, 'y') } }
    assert.call(actual == expected && log == seen && bytes == output, 'custom conversion order and partial writes')
    assert.call(TumblerClassNative.stats[:continuation_appended] == before[:continuation_appended], 'conversion takes Ruby suffix')
  end
  seen = []
  output = +'before'
  assert.call(catch(:stop) { receiver.row(->(_, _) { seen << output.b; throw :stop, :stopped }, output, 'x', 'y') } == :stopped && output == 'before' && seen == ['before'], 'prefix throw leaves buffer untouched')
  callback = ->(_, _) {}
  output = +'prefix:'
  before = TumblerClassNative.stats
  result = receiver.row(callback, output, 'x', 'y')
  assert.call(result.equal?(output) && output == 'prefix:[x](y)', 'existing destination identity')
  assert.call(TumblerClassNative.stats[:continuation_appended] - before[:continuation_appended] == (enabled ? 1 : 0), 'fused commit counter')
  previous = GC.stress
  begin
    GC.stress = true
    compare.call(:row, -> { seen = []; [[+'prefix:', 'x' * 4096, 'y' * 4096], ->(_, _) { seen << :once; GC.compact }, seen] })
    compare.call(:snapshot, -> { seen = []; [[+'prefix:', +'x', +'y'], ->(_, input) { seen << :once; input.replace('changed'); GC.compact }, seen] })
  ensure
    GC.stress = previous
  end
  compare.call(:visible, -> { seen = []; [[+'before', +'x'], ->(buffer, _) { seen << buffer.b; buffer.freeze }, seen] })
  buffer = +'before'
  assert.call(outcome.call { receiver.visible(->(output, _) { raise output }, buffer, 'x') } == [:error, 'RuntimeError', 'before<'] && buffer == 'before<', 'earlier visible write remains before prefix exception')
  # Fresh suffix pieces disappear; pre-callback snapshots stay real.
  measure = lambda do |method|
    100.times { output.clear; method.call(callback, output, 'x', 'y') }
    GC.start
    initial = GC.stat(:total_allocated_objects)
    1000.times { output.clear; method.call(callback, output, 'x', 'y') }
    GC.stat(:total_allocated_objects) - initial
  end
  %i[row snapshot single].each do |method|
    original = originals.fetch(method.to_s).bind(receiver)
    compiled = receiver.method(method)
    if method == :single
      original = ->(cb, out, left, _) { originals.fetch('single').bind_call(receiver, cb, out, left) }
      compiled = ->(cb, out, left, _) { receiver.single(cb, out, left) }
    end
    ruby_alloc, compiled_alloc = measure.call(original), measure.call(compiled)
    expected = method == :snapshot ? 1000 : 0
    assert.call(ruby_alloc >= (method == :snapshot ? 4000 : method == :row ? 3000 : 1000), "original allocations #{method}")
    assert.call(enabled ? (expected..expected+10).cover?(compiled_alloc) : compiled_alloc >= ruby_alloc-10, "fused allocations #{method}: #{compiled_alloc}")
  end
  # Yielding conversion is generic; independently rooted frames survive threads.
  threads = 2.times.map do |i|
    Thread.new(i) do |id; thread_log, convertible, thread_buffer|
      thread_log = []
      convertible = Object.new
      convertible.define_singleton_method(:to_s) { thread_log << :convert; Thread.pass; GC.start; "t#{id}" }
      thread_buffer = +''
      receiver.row(->(_, _) { thread_log << :prefix; Thread.pass }, thread_buffer, convertible, 'end')
      [thread_buffer, thread_log]
    end
  end
  threads.each_with_index { |thread, i| assert.call(thread.value == ["[t#{i}](end)", [:prefix, :convert]], 'thread conversion once') }
end
assert.call(TumblerClassNative.stats[:active_frames] == 0, 'root cleanup')
puts JSON.generate(checks: checks, mode: mode, probe: probe, yjit: RubyVM::YJIT.enabled?, stats: TumblerClassNative.stats, runtime: RUBY_DESCRIPTION)
