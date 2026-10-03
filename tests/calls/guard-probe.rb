# frozen_string_literal: true

directory, probe = ARGV
source = File.join(directory, 'input.rb')
original_module = Module.new { module_eval(File.read(source), source) }
original = Object.new.extend(original_module)
if probe == 'hook'
  module TumblerNative
    def self.singleton_method_added(name)
      return unless name == :response_page && !@replacing
      @replacing = true
      define_singleton_method(:response_page) { |title, text| 'hook replacement' }
      @replacing = false
    end
  end
  original.define_singleton_method(:response_page) { |title, text| 'hook replacement' }
end
require File.join(directory, 'tumbler_native.so')
receivers = [original, TumblerNative]
case probe
when 'replace'
  receivers.each { |receiver| receiver.define_singleton_method(:response_page) { |title, text| "changed #{title}" } }
when 'private', 'protected'
  receivers.each { |receiver| receiver.singleton_class.send(probe.to_sym, :response_page) }
when 'remove', 'undef'
  receivers.each do |receiver|
    owner = probe == 'remove' && receiver.equal?(original) ? original_module : receiver.singleton_class
    owner.send(probe == 'remove' ? :remove_method : :undef_method, :response_page)
    receiver.define_singleton_method(:method_missing) { |name, *args| name == :response_page ? 'missing replacement' : super(name, *args) }
  end
when 'prepend'
  receivers.each do |receiver|
    receiver.singleton_class.prepend(Module.new do
      def response_page(title, text)
        super + '!'
      end
    end)
  end
end
case probe
when 'decimal'
  Integer.define_method(:to_s) { 'changed decimal' }
when 'decimal_private', 'decimal_protected'
  Integer.class_eval { send(probe == 'decimal_private' ? :private : :protected, :to_s) }
when 'decimal_nonstring'
  Integer.define_method(:to_s) { nil }
when 'hash_methods'
  Hash.define_method(:[]=) { |key, value| raise 'literal must bypass override' }
  String.define_method(:hash) { raise 'literal String key must bypass override' }
  String.define_method(:eql?) { |other| raise 'literal String key must bypass override' }
end
if probe == 'mismatch'
  operation = TumblerNative.method(:fusion_length)
  args = %w[title body]
  10.times { operation.call(*args) }
  GC.start
  GC.disable
  before = GC.stat(:total_allocated_objects)
  100.times { operation.call(*args) }
  count = GC.stat(:total_allocated_objects) - before
  GC.enable
  raise 'mismatched build ID enabled private lookup' unless count >= 100
end
factory = lambda do |receiver|
  title, log = +'before', []
  body = Object.new
  body.define_singleton_method(:to_s) do
    log << :converted
    title.replace('after longer')
    receiver.define_singleton_method(:response_page) { |a, b| log << :replacement; 'later page' }
    GC.start
    GC.compact
    'body'
  end
  [title, body, log]
end
if probe == 'between_calls'
  inputs = receivers.map { |receiver| factory.call(receiver) }
  results = receivers.zip(inputs).map { |receiver, args| receiver.response_get(*args.take(2)) }
  raise 'conversion or later dispatch changed' unless results[0] == results[1] && inputs[0][2] == inputs[1][2] && inputs[1][2] == [:converted, :replacement]
else
  results = receivers.map { |receiver| receiver.response_get('title', 'body') }
  raise "bad #{probe}: #{results.inspect}" unless results[0] == results[1]
end
if %w[decimal decimal_private decimal_protected decimal_nonstring hash_methods].include?(probe)
  outcome = lambda do |receiver, method|
    receiver.public_send(method, 'title', 'body')
  rescue NoMethodError => error
    [error.class, error.name, error.args]
  end
  %i[response_rack_get response_rack_head call_graph].each do |method|
    expected = outcome.call(original, method)
    actual = outcome.call(TumblerNative, method)
    raise "changed literal or conversion semantics: #{probe}/#{method}" unless expected == actual
  end
end
GC.verify_compaction_references(double_heap: true, toward: :empty)
raise 'stale rooted entry after compaction' unless receivers[0].response_get('title', 'body') == receivers[1].response_get('title', 'body')
puts "PASS: #{probe}"
