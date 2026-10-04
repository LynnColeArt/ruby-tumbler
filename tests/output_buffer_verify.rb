# frozen_string_literal: true
require 'json'
require File.expand_path('config/application', Dir.pwd)
jit = ENV.fetch('TUMBLER_VERIFY_JIT', 'yjit')
Rails.application.config.yjit = jit == 'yjit'
Rails.application.initialize!
raise 'JIT configuration mismatch' unless RubyVM::YJIT.enabled? == (jit == 'yjit')
require '/tumbler/compiler/class_loader'
directory, mode, probe = ARGV
source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/buffers.rb'
if probe == 'stale-alias'
  ActionView::OutputBuffer.alias_method(:safe_append=, :to_s)
  begin
    Tumbler::ClassLoader.install(directory, source: source)
    raise 'stale alias accepted'
  rescue RuntimeError => error
    raise unless error.message == 'changed alias body/owner: safe_append='
  end
  puts JSON.generate(checks: 1, rejected: true, yjit: RubyVM::YJIT.enabled?)
  exit
end
ActionView::OutputBuffer.send(:private, :safe_append=) if probe == 'alias-private'
info = Tumbler::ClassLoader.install(directory, source: source)
original = info[:originals].fetch('safe_concat')
checks = 0
check = ->(condition, label) { raise label unless condition; checks += 1 }
if probe == 'alias-private'
  check.call(ActionView::OutputBuffer.private_method_defined?(:safe_append=), 'alias visibility retained')
end
if probe == 'override' || probe == 'private'
  String.class_eval do
    alias_method :tumbler_original_append, :<<
    if probe == 'override'
      define_method(:<<) { |value| tumbler_original_append('override:'); tumbler_original_append(value) }
    else
      private :<<
    end
  end
end

observe = ->(raw, part, ruby) do
  buffer = ActionView::OutputBuffer.allocate
  buffer.instance_variable_set(:@raw_buffer, raw)
  outcome = begin
    result = ruby ? original.bind_call(buffer, part) : buffer.safe_concat(part)
    [:return, result.equal?(buffer)]
  rescue StandardError => error
    [:error, error.class.name, error.message]
  end
  [outcome, raw.bytes, raw.encoding.name, raw.frozen?, buffer.raw_buffer.equal?(raw)]
end

encodings = [Encoding::UTF_8, Encoding::US_ASCII, Encoding::ASCII_8BIT, Encoding::UTF_16LE, Encoding::ISO_8859_1]
cases = ['', 'ascii', 'é水', "\xff".b, "a\0b"].product(encodings).map { |bytes, encoding| bytes.dup.force_encoding(encoding) }
cases.product(cases).each do |left, right|
  [false, true].each do |frozen|
    snapshots = [true, false].map do |ruby|
      raw = left.dup
      raw.freeze if frozen
      observe.call(raw, right.dup, ruby)
    end
    check.call(snapshots[0] == snapshots[1], "bytes/encoding/freeze/error differential #{[left.bytes, left.encoding.name, right.bytes, right.encoding.name, frozen, snapshots].inspect}")
  end
end
[false, true].each do |frozen|
  observations = [true, false].map do |ruby|
    raw = +'alias'
    raw.freeze if frozen
    observe.call(raw, raw, ruby)
  end
  check.call(observations[0] == observations[1], 'raw input self-alias')
end
[nil, 65, 0x1f600, -1, 0x110000, Object.new, 'safe'.html_safe, Class.new(String).new('subclass')].each do |part|
  check.call(observe.call(+'start', part, true) == observe.call(+'start', part, false), 'nonplain input fallback')
end
[nil, [], 'safe'.html_safe, Class.new(String).new('subclass')].each do |raw|
  # Nonstring raw buffers can still implement Ruby <<; compare those separately.
  buffer = ActionView::OutputBuffer.allocate
  results = [true, false].map do |ruby|
    value = raw&.dup
    buffer.instance_variable_set(:@raw_buffer, value)
    result = begin
      output = ruby ? original.bind_call(buffer, 'x') : buffer.safe_concat('x')
      [:return, output.equal?(buffer), value]
    rescue StandardError => error
      [:error, error.class.name, error.message]
    end
    result
  end
  check.call(results[0] == results[1], 'nonplain raw fallback')
end
%i[convert mutate collect raise throw].each do |behavior|
  results = [true, false].map do |ruby|
    events = []
    raw = +'before'
    part = Object.new
    part.define_singleton_method(:to_str) do
      events << :conversion
      raw.replace('changed') if behavior == :mutate
      if behavior == :collect
        GC.start
        GC.compact
      end
      raise 'conversion exception' if behavior == :raise
      throw :done, :thrown if behavior == :throw
      'converted'
    end
    outcome = catch(:done) { observe.call(raw, part, ruby) }
    [outcome, events, raw]
  end
  check.call(results[0] == results[1], "conversion/once #{behavior}")
end
results = [true, false].map do |ruby|
  raw = +'raw'
  raw.define_singleton_method(:<<) { |part| replace('singleton:' + part) }
  observe.call(raw, 'x', ruby)
end
check.call(results[0] == results[1], 'raw singleton dispatch')
if probe.nil?
  wrapper = ActionView::OutputBuffer.new.freeze
  check.call(wrapper.safe_concat('mutable raw').equal?(wrapper), 'frozen wrapper can mutate unfrozen raw')
  check.call(wrapper.raw_buffer == 'mutable raw', 'frozen wrapper bytes')
  raw = +''
  wrapper = ActionView::OutputBuffer.allocate
  wrapper.instance_variable_set(:@raw_buffer, raw)
  part = 'gc' * 4096
  begin
    GC.stress = true
    3.times { check.call(wrapper.safe_concat(part).equal?(wrapper), 'native roots under GC stress') }
  ensure
    GC.stress = false
  end
  GC.verify_compaction_references(expand_heap: true, toward: :empty)
  check.call(raw == part * 3 && wrapper.raw_buffer.equal?(raw), 'compaction preserves raw identity/bytes')
  threads = 2.times.map do
    Thread.new do |; thread_buffer, thread_part, conversion_count|
      thread_buffer = ActionView::OutputBuffer.new
      thread_part = Object.new
      conversion_count = 0
      thread_part.define_singleton_method(:to_str) { conversion_count += 1; Thread.pass; 't' }
      10.times { thread_buffer.safe_concat(thread_part) }
      [thread_buffer.raw_buffer, conversion_count]
    end
  end
  check.call(threads.map(&:value) == [['t' * 10, 10], ['t' * 10, 10]], 'concurrent original-body conversion once')
end
100.times do
  raw = 'x' * 4096
  check.call(observe.call(raw.dup, raw, true) == observe.call(raw.dup, raw, false), 'allocation/byte copy')
end
buffer = ActionView::OutputBuffer.new
raw = buffer.raw_buffer
before = TumblerClassNative.stats
begin
  buffer.send(:safe_append=, 'alias')
rescue NoMethodError
  raise unless probe == 'private'
end
check.call(buffer.raw_buffer.equal?(raw), 'alias retains buffer identity')
check.call(probe == 'override' ? raw == 'override:alias' : raw == 'alias', 'alias native bytes') unless probe == 'private'
check.call(TumblerClassNative.stats[:active_frames] == 0, 'frame cleanup after exceptions')
if probe.nil? || probe == 'alias-private'
  check.call(TumblerClassNative.stats[:string_appends] > before[:string_appends] == (mode == 'native'), 'alias selects native path')
end
puts JSON.generate(checks: checks, ruby: RUBY_DESCRIPTION, rails: Rails.version, yjit: RubyVM::YJIT.enabled?, stats: TumblerClassNative.stats)
