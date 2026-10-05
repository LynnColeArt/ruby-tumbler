# frozen_string_literal: true
gem 'prism', '1.8.1'
require 'prism'
require_relative '../compiler/template_sinks'
directory, plan_path, mode, initial = ARGV
tag_class = ActionView::Helpers::TagHelper::TagBuilder
original_tag = tag_class.instance_method(:content_tag_string)
case initial
when 'link'
  ActionView::Helpers::UrlHelper.define_method(:link_to) { |name, options| "initial link:#{name}" }
when 'content'
  ActionView::Helpers::TagHelper.define_method(:content_tag) { |name, content, options| "initial content:#{content}" }
when 'alias'
  ActionView::OutputBuffer.class_eval do
    alias_method :original_template_append, :append=
    def append=(value)
      self.original_template_append("initial alias:#{value}")
    end
  end
when 'link-missing'
  ActionView::Helpers::UrlHelper.send(:undef_method, :link_to)
when 'content-missing'
  ActionView::Helpers::TagHelper.send(:undef_method, :content_tag)
when 'alias-missing'
  ActionView::OutputBuffer.send(:undef_method, :append=)
end
template = File.read('work/rails/store/app/views/products/index.html.erb')
original_source = ActionView::Template::Handlers::ERB::Erubi.new(template, escape: false, trim: true).src
tag_source = tag_class.instance_method(:content_tag_string).source_location.first
Tumbler::ClassLoader.install(directory, source: tag_source)
plan = Tumbler::TemplateSinks.install(plan_path)
native_source = ActionView::Template::Handlers::ERB.erb_implementation.new(template, escape: false, trim: true).src
checks = 0
assert = ->(value, label) { raise "FAIL #{label}" unless value; checks += 1 }
assert.call(plan['sites'].length == 1 && native_source.include?('::TumblerClassNative.append_link'), 'actual row selected')
assert.call(native_source.include?('link_to "New product"'), 'conditional expression left alone')
Product = Struct.new(:name, :id)

factory = lambda do |value, change, events|
  view = ActionView::Base.empty
  view.instance_variable_set(:@products, [Product.new(value, 1), Product.new('second', 2)])
  output = ActionView::OutputBuffer.new('before:')
  view.instance_variable_set(:@output_buffer, output)
  view.define_singleton_method(:authenticated?) { false }
  view.define_singleton_method(:new_product_path) { '/products/new' }
  view.define_singleton_method(:product_path) do |id|
    events << [:path, id]
    if id == 1 && change == :replace_output
      @output_buffer = ActionView::OutputBuffer.new('replacement:')
    end
    "/products/#{id}?a=1&b=<x>"
  end
  if change == :content_during_url
    target = ActionView::Helpers::UrlHelper.instance_method(:url_target)
    view.define_singleton_method(:url_target) do |name, options|
      events << :url_target_callback
      define_singleton_method(:content_tag) { |*args| events << :custom_content; '<custom-content>'.html_safe }
      target.bind_call(self, name, options)
    end
  end
  if change == :link_initial
    view.define_singleton_method(:link_to) { |name, url| events << [:custom_link, name.to_s, url]; '<custom-link>'.html_safe }
  elsif change == :content_initial
    view.define_singleton_method(:content_tag) { |*args| events << :custom_content; 'custom <unsafe>' }
  elsif change == :private_link
    view.singleton_class.class_eval { private :link_to }
  elsif change == :private_content
    view.singleton_class.class_eval { private :content_tag }
  elsif change == :append_initial
    output.define_singleton_method(:append=) { |tag| events << [:observed_tag, tag.class.name, tag.b]; @raw_buffer << "custom:#{tag}" }
  elsif change == :private_append
    output.singleton_class.class_eval { private :append= }
  elsif change == :wrapper_frozen
    output.freeze
  elsif change == :raw_frozen
    output.raw_buffer.freeze
  elsif change == :raw_encoding
    output.raw_buffer.force_encoding('UTF-16LE')
  elsif change == :constructor
    ActiveSupport::SafeBuffer.include(Module.new do
      def initialize(value='') = super("included:#{value}")
    end)
  elsif change == :private_compiler_method
    view.define_singleton_method(:tumbler_link_to) { |*args| events << :unexpected_compiler_override; 'wrong' }
  elsif change == :private_compiler_producer
    tag_class.define_method(:tumbler_tag_producer) { |*args| events << :unexpected_producer_override; 'wrong' }
  end
  if %i[append_during_name private_append_during_name remove_append_during_name producer_during_name freeze_during_name gc_name throw_name].include?(change)
    name = Object.new
    name.define_singleton_method(:to_s) do
      events << :name_conversion
      case change
      when :append_during_name
        output.define_singleton_method(:append=) { |tag| events << [:observed_tag, tag.class.name, tag.b]; @raw_buffer << "changed:#{tag}" }
      when :private_append_during_name then output.singleton_class.class_eval { private :append= }
      when :remove_append_during_name then output.singleton_class.class_eval { undef_method :append= }
      when :producer_during_name
        tag_class.define_method(:content_tag_string) { |*args| events << :custom_producer; 'next tag'.html_safe }
      when :freeze_during_name then output.raw_buffer.freeze
      when :gc_name then GC.start; GC.compact
      when :throw_name then throw :stop, :thrown
      end
      'callback <name>'
    end
    view.instance_variable_get(:@products)[0].name = name
  end
  [view, output]
end

compare = lambda do |value, change=nil|
  outcomes = [false, true].map do |compiled|
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      tag_class.define_method(:content_tag_string, original_tag) unless compiled
      events = []
      begin
        view, output = factory.call(value, change, events)
        source = compiled ? native_source : original_source
        view.singleton_class.class_eval("def tumbler_test_render\n#{source}\nend", 'compiled_template.rb', 1)
        status = begin
          result = catch(:stop) { view.tumbler_test_render }
          [:ok, result.is_a?(Symbol) ? result : result.class.name]
        rescue NoMethodError => error
          [:error, error.class.name, error.name]
        rescue StandardError => error
          [:error, error.class.name, error.message]
        end
        current = view.instance_variable_get(:@output_buffer)
        Marshal.dump([status, output.raw_buffer.b, output.raw_buffer.encoding.name,
                      current.raw_buffer.b, current.equal?(output), events], writer)
      rescue Exception => error
        Marshal.dump([:test_error, error.full_message], writer)
      ensure
        writer.close
      end
      exit! 0
    end
    writer.close
    result = Marshal.load(reader)
    reader.close
    Process.wait(pid)
    result
  end
  assert.call(outcomes[0] == outcomes[1] && outcomes[0][0] != :test_error, "#{change.inspect}: #{outcomes.inspect}")
end

if initial
  compare.call('plain')
  compare.call('<unsafe>')
  assert.call(TumblerClassNative.stats[:tag_sink_commits] == 0, 'initial override never certified')
  puts JSON.generate(checks: checks, mode: mode, initial: initial, yjit: RubyVM::YJIT.enabled?)
  exit
end

[nil, false, true, 0, 2**100, '', 'plain', '<script>&"', 'Ω水', 'x'*8192,
 'trusted <b>'.html_safe, 'unsafe <b>'.html_safe.tap { |s| s.gsub!('unsafe', 'changed') },
 "\xff".b, 'Ω'.encode('UTF-16LE')].each { |value| compare.call(value) }
random = Random.new(20261004)
60.times { compare.call(random.bytes(random.rand(0..32)).force_encoding(%w[UTF-8 ASCII-8BIT US-ASCII ISO-8859-1].sample(random: random))) }
%i[replace_output content_during_url link_initial content_initial private_link private_content
   append_initial private_append wrapper_frozen raw_frozen raw_encoding constructor append_during_name private_append_during_name remove_append_during_name
   producer_during_name freeze_during_name gc_name throw_name private_compiler_method private_compiler_producer].each { |change| compare.call('plain <name>', change) }

# Unsupported syntax and changed source never reuse the lowered template.
['<%= link_to("a", "/a", class: "x") %>', '<%= link_to "/a" do %>body<% end %>',
 '<%= other.link_to("a", "/a") %>', '<%== link_to("a", "/a") %>', '<%= link_to(*args) %>'].each do |source|
  assert.call(Tumbler::TemplateSinks::LoweringErubi.new(source, escape: false, trim: true).sites.empty?, 'unsupported expression')
end
changed = template.sub('product.name', 'product.name.upcase')
assert.call(!Tumbler::TemplateSinks::InstalledErubi.new(changed, escape: false, trim: true).src.include?('append_link'), 'changed template falls back')
escaping = '<% @collection.each do |product| %><%= link_to(product.name, product_path(product.id)) %><% end %>'
unlowered = Tumbler::TemplateSinks::LoweringErubi.new(escaping, escape: false, trim: true)
assert.call(unlowered.sites.empty?, 'a block result is not assumed dead')
view, = factory.call('plain', nil, [])
observed = []
collection = Object.new
collection.define_singleton_method(:each) { |&block| observed << block.call(Product.new('plain', 1)) }
view.instance_variable_set(:@collection, collection)
view.singleton_class.class_eval("def escaping_render\n#{unlowered.src}\nend")
view.escaping_render
assert.call(observed.length == 1 && observed[0].is_a?(ActiveSupport::SafeBuffer), 'custom enumerator observes real tag')
captured = '<% captured = begin %><%= link_to("name", "/path") %><% end %>'
assert.call(Tumbler::TemplateSinks::LoweringErubi.new(captured, escape: false, trim: true).sites.empty?, 'begin result may escape')
[false, true, nil].each do |frozen|
  ActionView::Template.frozen_string_literal = frozen
  assert.call(Tumbler::TemplateSinks::InstalledErubi.new(template, escape: false, trim: true).src == plan['ruby_source_variants'][(!!frozen).to_s], 'literal mode selected')
end
ActionView::Template.frozen_string_literal = false
multiline = "<%= link_to(\n name,\n path\n) %>\n<%= __LINE__ %>"
lowered = Tumbler::TemplateSinks::LoweringErubi.new(multiline, escape: false, trim: true)
reference = ActionView::Template::Handlers::ERB::Erubi.new(multiline, escape: false, trim: true)
assert.call(lowered.sites.length == 1 && lowered.src.count("\n") == reference.src.count("\n"), 'multiline offsets preserved')
original_codegen = ActionView::Template::Handlers::ERB::Erubi.instance_method(:add_expression)
ActionView::Template::Handlers::ERB::Erubi.define_method(:add_expression) { |*args| original_codegen.bind_call(self, *args) }
assert.call(!Tumbler::TemplateSinks::InstalledErubi.new(template, escape: false, trim: true).src.include?('append_link'), 'changed code generator falls back')
ActionView::Template::Handlers::ERB::Erubi.define_method(:add_expression, original_codegen)

view, output = factory.call('plain', nil, [])
view.singleton_class.class_eval("def tumbler_test_render\n#{native_source}\nend")
before_render = TumblerClassNative.stats
view.tumbler_test_render
stats = TumblerClassNative.stats
assert.call(stats[:active_frames] == 0, 'frames cleaned up')
if plan['producer_execution'] == 'ruby'
  assert.call(stats[:template_producers] == (mode == 'mismatch' ? 0 : 2), 'Ruby producer selected')
  assert.call(%i[root_entries context_calls lexical_calls].all? { |key| stats[key] == before_render[key] }, 'no native producer bridges') unless mode == 'mismatch'
end
if mode == 'native'
  assert.call(stats[:template_links] == 2 && stats[:template_contents] == 2 && stats[:tag_sink_commits] == 2, 'actual native path')
  allocations = [false, true].map do |compiled|
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      tag_class.define_method(:content_tag_string, original_tag) unless compiled
      sample, = factory.call('plain', nil, [])
      sample.singleton_class.class_eval("def allocation_render\n#{compiled ? native_source : original_source}\nend")
      operation = -> { sample.instance_variable_set(:@output_buffer, ActionView::OutputBuffer.new); sample.allocation_render }
      500.times { operation.call }
      GC.start
      before = GC.stat(:total_allocated_objects)
      100.times { operation.call }
      Marshal.dump(GC.stat(:total_allocated_objects) - before, writer)
      writer.close
      exit! 0
    end
    writer.close
    result = Marshal.load(reader)
    reader.close
    Process.wait(pid)
    result
  end
  assert.call(allocations[0] - allocations[1] >= 400, "no per-tag method-binding clones: #{allocations}")
elsif mode == 'control'
  assert.call(stats[:template_links] == 2 && stats[:tag_sink_commits] == 0 && stats[:tag_sink_fallbacks] == 2, 'materializing control')
else
  assert.call(stats[:template_links] == 0 && stats[:template_link_fallbacks] == 2 && stats[:tag_sink_commits] == 0, 'unavailable adapter')
end
puts JSON.generate(checks: checks, mode: mode, yjit: RubyVM::YJIT.enabled?, stats: stats, sites: plan['sites'])
