# frozen_string_literal: true
require 'json'
require 'weakref'
require_relative 'materialized_continuation_fixture'
require_relative '../compiler/class_loader'
directory, mode, probe = ARGV
info = Tumbler::ClassLoader.install(directory, source: File.expand_path('materialized_continuation_fixture.rb', __dir__))
receiver = MaterializedContinuationFixture.new
originals = info.fetch(:originals)
checks = 0
assert = ->(value, label) { raise "FAIL #{label}" unless value; checks += 1 }
outcome = lambda do |&operation|
  operation.call
rescue NoMethodError => error
  [error.class.name, error.name, error.args]
rescue StandardError => error
  [error.class.name, error.message]
end
enabled = !%w[nopost generic].include?(mode)
materialized = enabled && mode != "nomaterialize"

if probe
  material_probe = probe.start_with?('material_')
  method = material_probe ? :page : :live
  key = material_probe ? :continuation_materialized : :continuation_strings
  before = TumblerClassNative.stats
  assert.call(receiver.public_send(method, ->(_) {}, 'x', 'y') == (material_probe ? '[x](y)' : 12), 'initial result')
  assert.call(TumblerClassNative.stats[key] - before[key] == ((material_probe ? materialized : enabled) ? 1 : 0), 'initial guarded success')
  mutated = false
  calls = 0
  callback = lambda do |_|
    calls += 1
    next if mutated
    mutated = true
    case probe.delete_prefix('material_')
    when 'bytesize' then String.class_eval { def bytesize = 17 }
    when 'bytesize_private' then String.send(:private, :bytesize)
    when 'plus'
      String.class_eval { alias_method :tumbler_original_plus, :+; def +(other) = tumbler_original_plus(other).tumbler_original_plus('!') }
    when 'plus_private' then String.send(:private, :+)
    when 'integer' then Integer.class_eval { alias_method :tumbler_original_mul, :*; def *(other) = tumbler_original_mul(other) + 13 }
    else raise 'unknown probe'
    end
  end
  before = TumblerClassNative.stats
  actual = outcome.call { receiver.public_send(method, callback, 'x', 'y') }
  actual_calls = calls
  expected = outcome.call { originals.fetch(method.to_s).bind_call(receiver, callback, 'x', 'y') }
  assert.call(actual == expected && actual_calls == 1 && calls == 2, 'current methods after callback/prefix once')
  assert.call(TumblerClassNative.stats[:continuation_fallbacks] - before[:continuation_fallbacks] == 1, 'guard falls back') if enabled
else
  # Build independent arguments/callbacks for each side: mutation is part of
  # the observable outcome, not shared test setup that can hide alias errors.
  compare = lambda do |method, factory|
    results = [true, false].map do |original|
      args, callback, observations = factory.call
      result = outcome.call { original ? originals.fetch(method.to_s).bind_call(receiver, callback, *args) : receiver.public_send(method, callback, *args) }
      [result, observations, args]
    end
    assert.call(results[0] == results[1], "differential #{method}")
  end
  ['', 'abc', 'é水', "a\0b", 'x' * 8192].each do |left|
    ['', 'z', 'Ω', 'y' * 4096].each do |right|
      %i[live snapshot aliases dead escaping page snapshot_page dead_page].each do |method|
        compare.call(method, -> { args = [left.dup, right.dup]; seen = []; [args, ->(value) { seen << :once; value.replace('changed'); GC.start; GC.compact }, seen] })
      end
    end
  end
  random = Random.new(20261004)
  encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE ISO-8859-1]
  200.times do
    left = random.bytes(random.rand(0..32)).force_encoding(encodings.sample(random: random))
    right = random.bytes(random.rand(0..32)).force_encoding(encodings.sample(random: random))
    %i[live snapshot aliases dead escaping page snapshot_page dead_page].each do |method|
      compare.call(method, -> { seen = []; [[left.dup, right.dup], ->(_) { seen << :once }, seen] })
    end
  end
  [0, 1, -1, 2**62 - 1, 2**100, nil, false, '2'].each do |scale|
    compare.call(:overflow, -> { seen = []; [['abc', scale], ->(_) { seen << :once }, seen] })
  end
  [:encoding, :singleton, :conversion].each do |change|
    %i[live snapshot aliases].each do |method|
      compare.call(method, lambda do
        seen = []
        left, right = +'x', +'y'
        callback = lambda do |input|
          seen << :once
          case change
          when :encoding then input.force_encoding('UTF-16LE')
          when :singleton then input.define_singleton_method(:+) { |_| 'changed' }
          when :conversion then input.replace('a' * 200)
          end
        end
        [[left, right], callback, seen]
      end)
    end
  end
  # Conversion effects, singleton overrides and subclasses must go through Ruby.
  [:custom, :singleton, :subclass].each do |kind|
    %i[live snapshot aliases dead escaping page snapshot_page dead_page].each do |method|
      compare.call(method, lambda do
        seen = []
        value = case kind
        when :custom
          Object.new.tap { |object| object.define_singleton_method(:to_s) { seen << :convert; 'custom' }; object.define_singleton_method(:==) { |other| other.class == self.class } }
        when :singleton then 'x'.dup.tap { |string| string.define_singleton_method(:+) { |_| 'override' } }
        when :subclass then Class.new(String).new('x')
        end
        # Comparing callback log/result suffices; independent subclasses don't
        # have identical Class identity, so keep the argument observation plain.
        args = [value, 'y']
        [args, ->(_) { seen << :once }, seen]
      end)
    end
  end
  before = TumblerClassNative.stats
  assert.call(receiver.live(->(_) {}, 'x', 'y') == 12, 'length tail')
  assert.call(TumblerClassNative.stats[:continuation_strings] - before[:continuation_strings] == (enabled ? 1 : 0), 'String region counter')
  seen = []
  before = TumblerClassNative.stats
  assert.call(catch(:done) { receiver.live(->(_) { seen << :once; throw :done, :stopped }, 'x', 'y') } == :stopped && seen == [:once], 'throw prefix once')
  assert.call(TumblerClassNative.stats[:continuation_attempts] == before[:continuation_attempts], 'no region after throw')
  # A callback can see/retain its input; the escaping result remains a real
  # fresh String and its contents are unaffected by subsequent input mutation.
  input = +'x'
  escaped = receiver.escaping(->(value) { seen << value.object_id }, input, 'y')
  assert.call(escaped == '[x]y' && !escaped.equal?(input), 'escaping result identity')
  input.replace('after')
  assert.call(escaped == '[x]y', 'escaping result owns snapshot')
  seen.clear
  assert.call(outcome.call { receiver.live(->(_) { seen << :once; raise 'prefix' }, 'x', 'y') } == ['RuntimeError', 'prefix'] && seen == [:once], 'prefix exception')
  factory = Object.new
  weak = nil
  factory.define_singleton_method(:make) { object = 'x' * 4096; weak = WeakRef.new(object); object }
  assert.call(receiver.rooted(-> { GC.start; GC.compact; raise 'unrooted' unless weak.weakref_alive? }, factory, 'y') == 4097, 'String rooted across prefix collection')
  previous = GC.stress
  begin
    GC.stress = true
    assert.call(receiver.snapshot(->(input) { input.replace('long mutation'); GC.compact }, +'x', 'y') == 4, 'snapshot under GC stress')
  ensure
    GC.stress = previous
  end
  before = TumblerClassNative.stats
  assert.call(receiver.page(->(_) {}, 'x', 'y') == '[x](y)', 'materialized bytes')
  assert.call(TumblerClassNative.stats[:continuation_materialized] - before[:continuation_materialized] == (materialized ? 1 : 0), 'materialized region counter')
  input = +'original'
  assert.call(receiver.identity(->(_) {}, input).equal?(input), 'borrowed identity stays real')
  result = receiver.page(->(_) {}, input, 'suffix')
  assert.call(result.class == String && !result.frozen? && !result.equal?(input), 'fresh mutable plain String')
  result.replace('result mutation')
  assert.call(input == 'original', 'output mutation cannot mutate inputs')
  assert.call(receiver.rooted_page(-> { GC.start; GC.compact; raise 'unrooted' unless weak.weakref_alive? }, factory, 'y') == '[' + 'x' * 4096 + '](y)', 'materialization inputs remain rooted')
  begin
    GC.stress = true
    assert.call(receiver.page(->(input) { input.replace('changed'); GC.compact }, +'x', 'y') == '[changed](y)', 'materialization under stress/compaction')
  ensure
    GC.stress = previous
  end
  # Allocation reduction is checked independently of timing, with stable inputs.
  operation = receiver.method(:live)
  original = originals.fetch('live').bind(receiver)
  callback = ->(_) {}
  measure = lambda do |method|
    100.times { method.call(callback, 'x', 'y') }
    GC.start
    initial = GC.stat(:total_allocated_objects)
    1000.times { method.call(callback, 'x', 'y') }
    GC.stat(:total_allocated_objects) - initial
  end
  ruby_alloc, compiled_alloc = measure.call(original), measure.call(operation)
  assert.call(ruby_alloc >= 3000 && (enabled ? compiled_alloc < 10 : compiled_alloc >= 3000), 'three temporary Strings removed only with regions')
  ruby_alloc = measure.call(originals.fetch('snapshot').bind(receiver))
  compiled_alloc = measure.call(receiver.method(:snapshot))
  assert.call(ruby_alloc >= 2000 && (enabled ? (1000..1010).cover?(compiled_alloc) : compiled_alloc >= 2000), 'prefix snapshot retained; only suffix String removed')
  ruby_alloc = measure.call(originals.fetch('page').bind(receiver))
  compiled_alloc = measure.call(receiver.method(:page))
  assert.call(ruby_alloc >= 3000 && (materialized ? (1000..1010).cover?(compiled_alloc) : compiled_alloc >= 3000), 'three-to-one String allocation')
  ruby_alloc = measure.call(originals.fetch('snapshot_page').bind(receiver))
  compiled_alloc = measure.call(receiver.method(:snapshot_page))
  assert.call(ruby_alloc >= 4000 && (materialized ? (2000..2010).cover?(compiled_alloc) : compiled_alloc >= 4000), 'snapshot retained; four-to-two String allocation')
end
assert.call(TumblerClassNative.stats[:active_frames] == 0, 'all roots cleaned')
puts JSON.generate(checks: checks, mode: mode, probe: probe, stats: TumblerClassNative.stats, runtime: RUBY_DESCRIPTION)
