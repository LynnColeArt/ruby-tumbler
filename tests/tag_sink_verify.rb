# frozen_string_literal: true
require 'json'
require 'action_view'
require 'active_support/core_ext'
require_relative '../compiler/class_loader'
directory, mode, initial = ARGV
klass = ActionView::Helpers::TagHelper::TagBuilder
original = klass.instance_method(:content_tag_string)
if initial == 'output'
  ActionView::OutputBuffer.class_eval { alias_method :old_append, :<<; def <<(value) = old_append("initial:#{value}") }
elsif initial == 'safety'
  ActiveSupport::SafeBuffer.define_method(:html_safe?) { false }
end
source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb'
info = Tumbler::ClassLoader.install(directory, source: source)
if ENV['TUMBLER_TEMPLATE_REGRESSION_PLAN']
  require_relative '../compiler/template_sinks'
  Tumbler::TemplateSinks.install(ENV.fetch('TUMBLER_TEMPLATE_REGRESSION_PLAN'))
end
checks = 0
assert = ->(value, label) { raise "FAIL #{label}" unless value; checks += 1 }
raw = ->(output) { output.instance_variable_get(:@raw_buffer) }
outcome = lambda do |output, events, &operation|
  result = begin
    value = operation.call
    [:ok, value.class.name, value.equal?(output), value.is_a?(String) ? [value.b, value.encoding.name] : value.is_a?(Symbol) ? value : nil]
  rescue NoMethodError => error
    [:error, error.class.name, error.name, error.args.map { |v| v.is_a?(String) ? [v.b, v.encoding.name, v.class.name] : v.class.name }]
  rescue StandardError => error
    [:error, error.class.name, error.message]
  end
  buffer = raw.call(output)
  [result, buffer.b, buffer.encoding.name, buffer.frozen?, events]
end
perform = lambda do |compiled, output, builder, args|
  if compiled
    TumblerClassNative.append_tag(output, builder, *args)
  else
    output << original.bind_call(builder, *args)
  end
end
compare = lambda do |factory|
  results = [false, true].map do |compiled|
    output, builder, args, events = factory.call
    outcome.call(output, events) { perform.call(compiled, output, builder, args) }
  end
  assert.call(results[0] == results[1], "differential: #{results.inspect}")
end
if initial
  compare.call(-> { [ActionView::OutputBuffer.new('prefix:'), klass.new(ActionView::Base.empty), ['a', '<>&', nil, false], []] })
  assert.call(TumblerClassNative.stats[:tag_sink_commits] == 0, 'initial arbitrary contract rejected')
else
  contents = [nil, false, true, 0, 2**100, '', 'plain', '<>&"\'', 'Ω水', 'trusted <b>'.html_safe,
              'unsafe <b>'.html_safe.tap { |v| v.gsub!('unsafe', 'changed') }, "\xff".b, 'Ω'.encode('UTF-16LE')]
  options = [nil, {}, {href: '/products?a=1&b=2'}, {class: ['one', 'two'], disabled: true}, {data: {test: '<x>'}, aria: {label: '<name>'}}]
  %w[a pre textarea].product(contents, options, [true, false]).each do |name, content, attrs, escape|
    compare.call(-> { [ActionView::OutputBuffer.new('prefix:'), klass.new(ActionView::Base.empty), [name, content, attrs&.deep_dup, escape], []] })
  end
  random = Random.new(20261004)
  encodings = %w[UTF-8 ASCII-8BIT US-ASCII UTF-16LE ISO-8859-1]
  200.times do
    value = random.bytes(random.rand(0..32)).force_encoding(encodings.sample(random: random))
    escape = random.rand(2).zero?
    compare.call(-> { [ActionView::OutputBuffer.new('before:'), klass.new(ActionView::Base.empty), ['a', value.dup, nil, escape], []] })
  end
  %i[replace freeze encoding alias singleton subclass wrapper_frozen].each do |change|
    compare.call(lambda do
      events = []
      output = change == :subclass ? Class.new(ActionView::OutputBuffer).new('before:') : ActionView::OutputBuffer.new('before:')
      output.freeze if change == :wrapper_frozen
      output.define_singleton_method(:<<) { |value| events << [:append, value.class.name, value.b]; :custom } if change == :singleton
      old = raw.call(output)
      content = change == :alias ? old : Object.new
      if change != :alias
        content.define_singleton_method(:to_s) do
          events << [:convert, old.b]
          case change
          when :replace then output.instance_variable_set(:@raw_buffer, +'new:')
          when :freeze then old.freeze
          when :encoding then old.force_encoding('UTF-16LE')
          end
          GC.start; GC.compact
          'text <b>'
        end
      end
      [output, klass.new(ActionView::Base.empty), ['a', content, nil, false], events]
    end)
  end
  compare.call(lambda do
    output, events = ActionView::OutputBuffer.new('before:'), []
    name = Object.new
    name.define_singleton_method(:to_s) { events << :name; 'a' }
    attribute = Object.new
    attribute.define_singleton_method(:to_s) { events << :attribute; raw.call(output).replace('attribute:'); '/x?a=<b>' }
    content = Object.new
    content.define_singleton_method(:to_s) { events << [:content, raw.call(output).b]; 'text <b>' }
    [output, klass.new(ActionView::Base.empty), [name, content, {href: attribute}, true], events]
  end)
  compare.call(lambda do
    output, events = ActionView::OutputBuffer.new('before:'), []
    value = Class.new(String).new('<custom>')
    value.define_singleton_method(:to_s) { events << :to_s; 'changed' }
    [output, klass.new(ActionView::Base.empty), ['a', value, nil, false], events]
  end)
  compare.call(lambda do
    output, events = ActionView::OutputBuffer.new('before:'), []
    first, count = +'a', 0
    name = Object.new
    name.define_singleton_method(:to_s) do
      count += 1
      events << [:name_conversion, count]
      count == 1 ? first : (first.replace('textarea'); 'b')
    end
    [output, klass.new(ActionView::Base.empty), [name, 'text', nil, false], events]
  end)
  # Each callback mutation gets an independent process on each side. Live
  # lexical constants must be read at their original point in the prefix.
  %w[pre_content escape_module private_prefix].each do |probe|
    results = [false, true].map do |compiled|
      reader, writer = IO.pipe
      child = fork do
        reader.close
        begin
          output, events = ActionView::OutputBuffer.new('before:'), []
          builder = klass.new(ActionView::Base.empty)
          name, content, escape = 'a', 'text', false
          case probe
          when 'pre_content'
            name = Object.new
            name.define_singleton_method(:to_s) do
              events << :name
              klass.const_set(:PRE_CONTENT_STRINGS, Hash.new('live:')) unless klass.const_defined?(:PRE_CONTENT_STRINGS, false)
              'a'
            end
          when 'escape_module'
            escape = true
            content = Object.new
            content.define_singleton_method(:present?) do
              events << :present
              util = Module.new
              util.define_singleton_method(:unwrapped_html_escape) { |value| events << [:escape, value.equal?(content)]; 'escaped' }
              erb = Module.new
              erb.const_set(:Util, util)
              klass.const_set(:ERB, erb)
              true
            end
          when 'private_prefix'
            builder.define_singleton_method(:tumbler_tag_producer) { |*args| events << :wrong_prefix; 'wrong' }
          end
          result = outcome.call(output, events) { perform.call(compiled, output, builder, [name, content, nil, escape]) }
          Marshal.dump(result, writer)
          writer.close
          exit! 0
        rescue Exception => error
          warn error.full_message
          exit! 1
        end
      end
      writer.close
      bytes = reader.read
      reader.close
      Process.wait(child)
      raise "prefix probe #{probe}/#{compiled} failed" unless $?.success?
      Marshal.load(bytes)
    end
    assert.call(results[0] == results[1], "live prefix #{probe}: #{results.inspect}")
  end
  # Capture's temporary destination is selected at the actual commit checkpoint.
  output = ActionView::OutputBuffer.new('outside:')
  result = output.capture { TumblerClassNative.append_tag(output, klass.new(ActionView::Base.empty), 'a', '<x>', nil) }
  assert.call(result == '<a>&lt;x&gt;</a>' && result.html_safe? && raw.call(output) == 'outside:', 'capture restores original buffer')
  before = TumblerClassNative.stats
  output = ActionView::OutputBuffer.new('before:')
  assert.call(TumblerClassNative.append_tag(output, klass.new(ActionView::Base.empty), 'a', '<x>', nil).equal?(output), 'wrapper identity')
  assert.call(raw.call(output) == 'before:<a>&lt;x&gt;</a>', 'escaped tag bytes')
  assert.call(TumblerClassNative.stats[:tag_sink_commits] - before[:tag_sink_commits] == (mode == 'native' ? 1 : 0), 'sink commit counter')
  before = TumblerClassNative.stats
  events = []
  object = Object.new
  object.define_singleton_method(:to_s) { events << :convert; throw :stop, :stopped }
  assert.call(catch(:stop) { TumblerClassNative.append_tag(output, klass.new(ActionView::Base.empty), 'a', object, nil, false) } == :stopped && events == [:convert], 'throw conversion once')
  assert.call(TumblerClassNative.stats[:tag_sink_attempts] == before[:tag_sink_attempts], 'no commit checkpoint after throw')
  previous = GC.stress
  begin
    GC.stress = true
    compare.call(-> { [ActionView::OutputBuffer.new('prefix:'), klass.new(ActionView::Base.empty), ['a', 'text' * 512, {href: '/x'}, true], []] })
  ensure
    GC.stress = previous
  end
  # Fork each side independently so earlier invalidation cannot hide a later one.
  probes = %w[append private_append safe_to_s private_to_s safe_predicate private_predicate nil_predicate
              html_safe initialize include_initialize new constant shadow raw_append private_raw producer private_producer producer_during]
  probes.each do |probe|
    results = [false, true].map do |compiled|
      reader, writer = IO.pipe
      child = fork do
        reader.close
        begin
          output, events = ActionView::OutputBuffer.new('before:'), []
          builder = klass.new(ActionView::Base.empty)
          changed = false
          mutate = lambda do
            next if changed
            changed = true
            case probe
            when 'append' then ActionView::OutputBuffer.define_method(:<<) { |value| events << [:append, value.class.name, value.b]; :custom }
            when 'private_append' then ActionView::OutputBuffer.send(:private, :<<)
            when 'safe_to_s' then ActiveSupport::SafeBuffer.define_method(:to_s) { events << :safe_to_s; 'unsafe <b>' }
            when 'private_to_s' then ActiveSupport::SafeBuffer.send(:private, :to_s)
            when 'safe_predicate' then ActiveSupport::SafeBuffer.define_method(:html_safe?) { events << :safe_predicate; false }
            when 'private_predicate' then ActiveSupport::SafeBuffer.send(:private, :html_safe?)
            when 'nil_predicate' then NilClass.define_method(:nil?) { false }
            when 'html_safe' then String.define_method(:html_safe) { events << :html_safe; 'unsafe <b>' }
            when 'initialize'
              init = ActiveSupport::SafeBuffer.instance_method(:initialize)
              ActiveSupport::SafeBuffer.define_method(:initialize) { |value=''| events << :initialize; init.bind_call(self, "init:#{value}") }
            when 'include_initialize'
              ActiveSupport::SafeBuffer.include(Module.new do
                define_method(:initialize) { |value=''| events << :include_initialize; super("included:#{value}") }
              end)
            when 'new'
              constructor = ActiveSupport::SafeBuffer.method(:new)
              ActiveSupport::SafeBuffer.define_singleton_method(:new) { |value| events << :new; constructor.call("new:#{value}") }
            when 'constant'
              ActiveSupport.send(:remove_const, :SafeBuffer)
              ActiveSupport.const_set(:SafeBuffer, Class.new(String) { def html_safe? = true })
            when 'shadow'
              support = Module.new
              support.const_set(:SafeBuffer, Class.new(String) { def html_safe? = true })
              String.const_set(:ActiveSupport, support)
            when 'raw_append'
              original_append = String.instance_method(:<<)
              String.define_method(:<<) { |part| events.push(:raw_append); original_append.bind_call(self, part) }
            when 'private_raw' then String.send(:private, :<<)
            when 'producer', 'producer_during'
              klass.define_method(:content_tag_string) { |*_| events << :producer; 'custom <b>'.html_safe }
            when 'private_producer' then klass.send(:private, :content_tag_string)
            end
          end
          if %w[producer private_producer].include?(probe)
            mutate.call
            content = 'text'
          else
            content = Object.new
            content.define_singleton_method(:to_s) { events.push(:convert); mutate.call; 'text <b>' }
          end
          before = TumblerClassNative.stats
          result = outcome.call(output, events) do
            if compiled
              TumblerClassNative.append_tag(output, builder, 'a', content, nil, false)
            elsif %w[producer private_producer].include?(probe)
              output << builder.public_send(:content_tag_string, 'a', content, nil, false)
            else
              output << original.bind_call(builder, 'a', content, nil, false)
            end
          end
          stats = TumblerClassNative.stats
          entry = %w[producer private_producer].include?(probe)
          # producer_during preserves the active original body; its result is safe.
          expected_commit = mode == 'native' && probe == 'producer_during'
          raise 'wrong native commit after mutation' if compiled && stats[:tag_sink_commits] - before[:tag_sink_commits] != (expected_commit ? 1 : 0)
          raise 'wrong entry fallback' if compiled && entry && stats[:tag_entry_fallbacks] - before[:tag_entry_fallbacks] != 1
          Marshal.dump(result, writer)
          writer.close
          exit! 0
        rescue Exception => error
          warn "#{probe}/#{compiled}: #{error.full_message}"
          exit! 1
        end
      end
      writer.close
      value = reader.read
      reader.close
      Process.wait(child)
      raise "probe #{probe}/#{compiled} failed" unless $?.success?
      Marshal.load(value)
    end
    assert.call(results[0] == results[1], "mutation #{probe}: #{results.inspect}")
  end
  # No options/content callbacks: isolate one consumed result's allocation.
  builder = klass.new(ActionView::Base.empty)
  output = ActionView::OutputBuffer.new
  measure = lambda do |compiled|
    100.times { raw.call(output).clear; perform.call(compiled, output, builder, ['a', 'plain', nil, false]) }
    args = ['a', 'plain', nil, false]
    GC.start
    allocation_baseline = GC.stat(:total_allocated_objects)
    1000.times { raw.call(output).clear; perform.call(compiled, output, builder, args) }
    GC.stat(:total_allocated_objects) - allocation_baseline
  end
  ruby_alloc, compiled_alloc = measure.call(false), measure.call(true)
  # perform's splat allocates the same argv Array on both sides.
  assert.call(ruby_alloc - compiled_alloc >= (mode == 'native' ? 2000 : 1000), 'producer result allocation removed') unless mode == 'mismatch'
end
assert.call(TumblerClassNative.stats[:active_frames] == 0, 'root cleanup')
puts JSON.generate(checks: checks, mode: mode, initial: initial, stats: TumblerClassNative.stats,
                   runtime: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, actionview: Gem.loaded_specs.fetch('actionview').version.to_s)
