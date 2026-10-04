# frozen_string_literal: true
require File.expand_path('config/environment.rb', Dir.pwd)
Rails.application.eager_load!
require '/tumbler/compiler/class_loader'
klass = ActionView::Helpers::TagHelper::TagBuilder
original = klass.instance_method(:content_tag_string)
source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb'
checks = 0
directory = ARGV.fetch(0, '/tumbler/build/rails-class/tag-fused')
%w[html initialize].each do |changed|
  child = fork do
    # Matching a custom method to its own source file must not prove fusion safe.
    path = "/tmp/tumbler-#{changed}.rb"
    File.write(path, changed == 'html' ? "class String; def html_safe; 'custom:' + self; end; end" :
      "module ActiveSupport; class SafeBuffer; def initialize(value=''); super('custom:' + value); end; end; end")
    load path
    raise 'arbitrary source accepted as proof' if Tumbler::ClassLoader.safe_candidate
    Tumbler::ClassLoader.install(directory, source: source)
    builder = klass.new(ActionView::Base.empty)
    raise 'initial override bypassed' unless builder.content_tag_string('a', 'value', nil, false) == original.bind_call(builder, 'a', 'value', nil, false)
    raise 'unproved fusion ran' unless TumblerClassNative.stats.slice(:fused, :fallback) == {fused: 0, fallback: 1}
    exit! 0
  end
  Process.wait(child)
  raise "initial #{changed} override failed" unless $?.success?
  checks += 1
end
Tumbler::ClassLoader.install(directory, source: source)
builder = klass.new(ActionView::Base.empty)
outcome = ->(&block) do
  value = block.call
  [:value, value, value.class, value.encoding, value.html_safe?, value.frozen?]
rescue StandardError => e
  [:error, e.class, e.message]
end
names = ['a', 'pre', 'textarea']
contents = [nil, false, true, 0, 2**100, '', 'plain', '<>&"\'', 'Ω', 'trusted'.html_safe,
            "\xFF".b, 'Ω'.encode('UTF-16LE')]
options = [nil, {}, {href: '/products?a=1&b=2'}, {class: ['one', 'two'], disabled: true}]
names.product(contents, options, [true, false]).each do |name, content, attrs, escape|
  expected = outcome.call { original.bind_call(builder, name, content, attrs, escape) }
  actual = outcome.call { builder.content_tag_string(name, content, attrs, escape) }
  raise "tag mismatch #{[name, content, attrs, escape].inspect}: #{expected.inspect} / #{actual.inspect}" unless actual == expected
  checks += 1
end
raise 'fusion never executed' unless TumblerClassNative.stats[:fused] > 0
before_stress = TumblerClassNative.stats[:fused]
GC.stress = true
10.times do
  expected = original.bind_call(builder, 'a', 'large' * 100, nil, false)
  actual = builder.content_tag_string('a', 'large' * 100, nil, false)
  raise 'GC stress output mismatch' unless expected == actual && actual.html_safe?
  checks += 1
end
GC.stress = false
GC.compact
raise 'GC stress did not exercise fusion' unless TumblerClassNative.stats[:fused] - before_stress == 10
actual = builder.content_tag_string('a', 'after compact', nil, false)
raise 'compaction disabled/broke fusion' unless actual == original.bind_call(builder, 'a', 'after compact', nil, false) && TumblerClassNative.stats[:fused] - before_stress == 11
checks += 1

# Each mutation starts in a fork of the same valid parent. Restoring a method
# can leave a different VM entry, permanently disabling a previous snapshot;
# sequential mutations would let that earlier invalidation mask later bugs.
mutations = []
verify_mutation = ->(label, &block) do
  child = fork do
    before = TumblerClassNative.stats
    block.call
    after = TumblerClassNative.stats
    raise "#{label}: fallback not exercised" unless after[:fallback] - before[:fallback] == 1 && after[:fused] == before[:fused]
    exit! 0
  end
  Process.wait(child)
  raise "mutation failed: #{label}" unless $?.success?
  mutations << label
  checks += 1
end
compare = -> do
  expected = outcome.call { original.bind_call(builder, 'a', 'value', nil, false) }
  actual = outcome.call { builder.content_tag_string('a', 'value', nil, false) }
  raise "changed behavior: #{expected.inspect} / #{actual.inspect}" unless expected == actual
end
verify_mutation.call('String#html_safe') do
  String.define_method(:html_safe) { [:custom, self.dup] }
  raise 'changed html_safe dispatch lost' unless builder.content_tag_string('a', 'value', nil, false) == original.bind_call(builder, 'a', 'value', nil, false)
end
verify_mutation.call('SafeBuffer.new') do
  original_new = ActiveSupport::SafeBuffer.method(:new)
  ActiveSupport::SafeBuffer.define_singleton_method(:new) { |value| original_new.call('custom:' + value) }
  compare.call
end
verify_mutation.call('private String#html_safe') do
  String.send(:private, :html_safe)
  expected = outcome.call { original.bind_call(builder, 'a', 'value', nil, false) }
  actual = outcome.call { builder.content_tag_string('a', 'value', nil, false) }
  raise 'private html_safe mismatch' unless expected[0..1] == actual[0..1]
end
verify_mutation.call('conversion callback') do
  events = []
  changing = Object.new
  changing.define_singleton_method(:to_s) do
    events << :conversion
    String.define_method(:html_safe) { :changed_during_conversion }
    'dynamic'
  end
  actual = builder.content_tag_string('a', changing, nil, false)
  actual_events = events.dup
  events.clear
  expected = original.bind_call(builder, 'a', changing, nil, false)
  raise 'conversion invalidation mismatch' unless actual == expected && events == actual_events && events == [:conversion]
end
verify_mutation.call('SafeBuffer#initialize') do
  initialize = ActiveSupport::SafeBuffer.instance_method(:initialize)
  ActiveSupport::SafeBuffer.define_method(:initialize) { |value=''| initialize.bind_call(self, 'custom:' + value) }
  compare.call
end
verify_mutation.call('SafeBuffer included initialize intercepts super') do
  ActiveSupport::SafeBuffer.include(Module.new do
    def initialize(value='')
      super("included:#{value}")
    end
  end)
  compare.call
end
verify_mutation.call('String#initialize') do
  initialize = String.instance_method(:initialize)
  String.define_method(:initialize) { |value=''| initialize.bind_call(self, 'string:' + value) }
  compare.call
end
verify_mutation.call('SafeBuffer constant') do
  ActiveSupport.send(:remove_const, :SafeBuffer)
  ActiveSupport.const_set(:SafeBuffer, Class.new(String))
  compare.call
end
verify_mutation.call('String lexical shadow') do
  shadow = Module.new
  shadow.const_set(:SafeBuffer, Class.new(String))
  String.const_set(:ActiveSupport, shadow)
  compare.call
end
verify_mutation.call('String ancestor shadow') do
  shadow = Module.new
  shadow.const_set(:SafeBuffer, Class.new(String))
  ancestor = Module.new
  ancestor.const_set(:ActiveSupport, shadow)
  String.prepend(ancestor)
  compare.call
end
verify_mutation.call('private String lexical shadow') do
  shadow = Module.new
  shadow.const_set(:SafeBuffer, Class.new(String))
  String.const_set(:ActiveSupport, shadow)
  String.private_constant(:ActiveSupport)
  compare.call
end
verify_mutation.call('included ancestor shadow') do
  shadow = Module.new
  shadow.const_set(:SafeBuffer, Class.new(String))
  ancestor = Module.new
  ancestor.const_set(:ActiveSupport, shadow)
  String.include(ancestor)
  compare.call
end
verify_mutation.call('Object root replacement') do
  shadow = Module.new
  shadow.const_set(:SafeBuffer, Class.new(String))
  Object.send(:remove_const, :ActiveSupport)
  Object.const_set(:ActiveSupport, shadow)
  compare.call
end
verify_mutation.call('missing Object root with Kernel shadow') do
  shadow = Module.new
  shadow.const_set(:SafeBuffer, Class.new(String))
  Kernel.const_set(:ActiveSupport, shadow)
  Object.send(:remove_const, :ActiveSupport)
  compare.call
end
verify_mutation.call('missing Object root with const_missing') do
  support = ActiveSupport
  Object.send(:remove_const, :ActiveSupport)
  events = []
  String.define_singleton_method(:const_missing) do |name|
    events << name
    name == :ActiveSupport ? support : super(name)
  end
  actual = outcome.call { builder.content_tag_string('a', 'value', nil, false) }
  actual_events = events.dup
  events.clear
  expected = outcome.call { original.bind_call(builder, 'a', 'value', nil, false) }
  raise 'guard invoked const_missing' unless actual == expected && events == actual_events && events == [:ActiveSupport]
end
verify_mutation.call('Object root autoload timing') do
  original_html = String.instance_method(:html_safe)
  $tumbler_original_support = ActiveSupport
  $tumbler_root_events = []
  path = '/tmp/tumbler-root-autoload.rb'
  File.write(path, "$tumbler_root_events << :autoload; Object.const_set(:ActiveSupport, $tumbler_original_support); String.define_method(:html_safe) { :changed_by_root_autoload }")
  Object.send(:remove_const, :ActiveSupport)
  Object.autoload(:ActiveSupport, path)
  actual = outcome.call { builder.content_tag_string('a', 'value', nil, false) }
  actual_events = $tumbler_root_events.dup
  Object.send(:remove_const, :ActiveSupport)
  $LOADED_FEATURES.delete(path)
  Object.autoload(:ActiveSupport, path)
  String.define_method(:html_safe, original_html)
  $tumbler_root_events.clear
  expected = outcome.call { original.bind_call(builder, 'a', 'value', nil, false) }
  raise 'guard changed root autoload timing' unless actual == expected && $tumbler_root_events == actual_events && actual_events == [:autoload]
end
verify_mutation.call('private SafeBuffer constant') do
  ActiveSupport.send(:private_constant, :SafeBuffer)
  compare.call
end
verify_mutation.call('autoload changes dispatch') do
  original_html = String.instance_method(:html_safe)
  ancestor = Module.new
  Object.const_set(:TumblerConstantAncestor, ancestor)
  $tumbler_shadow = Module.new
  $tumbler_shadow.const_set(:SafeBuffer, Class.new(String))
  $tumbler_autoload_events = []
  path = '/tmp/tumbler-shadow-autoload.rb'
  File.write(path, "$tumbler_autoload_events << :autoload; TumblerConstantAncestor.const_set(:ActiveSupport, $tumbler_shadow); String.define_method(:html_safe) { :changed_by_autoload }")
  String.prepend(ancestor)
  ancestor.autoload(:ActiveSupport, path)
  # Native executes first with an unchanged method dependency. Triggering the
  # autoload in a guard would change dispatch too early and return the wrong value.
  actual = outcome.call { builder.content_tag_string('a', 'value', nil, false) }
  actual_events = $tumbler_autoload_events.dup
  ancestor.send(:remove_const, :ActiveSupport)
  $LOADED_FEATURES.delete(path)
  ancestor.autoload(:ActiveSupport, path)
  String.define_method(:html_safe, original_html)
  $tumbler_autoload_events.clear
  expected = outcome.call { original.bind_call(builder, 'a', 'value', nil, false) }
  raise 'guard changed autoload timing' unless actual == expected && $tumbler_autoload_events == actual_events && actual_events == [:autoload]
end
verify_mutation.call('prepended html_safe') do
  ancestor = Module.new
  ancestor.define_method(:html_safe) { 'prepended:' + self }
  String.prepend(ancestor)
  compare.call
end
child = fork do
  Object.private_constant(:ActiveSupport)
  before = TumblerClassNative.stats
  compare.call
  after = TumblerClassNative.stats
  raise 'private root broke valid lexical fusion' unless after[:fused] - before[:fused] == 1 && after[:fallback] == before[:fallback]
  exit! 0
end
Process.wait(child)
raise 'private Object root failed' unless $?.success?
checks += 1
puts JSON.generate(checks: checks, stats: TumblerClassNative.stats, independently_verified_fallbacks: mutations,
                   fused_gc_stress_calls: 10, ruby: RUBY_DESCRIPTION)
