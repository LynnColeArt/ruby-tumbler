# frozen_string_literal: true
if $PROGRAM_NAME == __FILE__
  gem 'prism', '1.8.1'
  require 'prism'
end
require 'action_view'
require 'active_support/core_ext'
require 'fileutils'
require_relative 'class_loader'

module Tumbler
  module TemplateSinks
    URL_SHA = 'ebdccd38cf87f6f83d758ba424df61d72c8033629f0e70a8ddb21b7b8ed086ee'
    TAG_SHA = '288d9d14a4ad23077d998f80a4ab88f609373b5f73f6d278b750c65170e11b4f'
    CODEGEN_SHA = {ActionView::Template::Handlers::ERB::Erubi => 'a8f9d22dfce5478e89815c96a9b2035ca7c2dd0fbabe4774b2e30f0e9f99bf49',
                   ::Erubi::Engine => '14f7c8de3faff065c87bd923295e4717600468c3a4fa48df8ef6983710b55ef1'}.freeze
    Prefix = Module.new
    ProducerPrefix = Module.new
    module_function

    def nodes(node, &block)
      yield node
      node.compact_child_nodes.each { |child| nodes(child, &block) }
    end

    def method_node(path, name)
      result = Prism.parse_file(path)
      raise 'invalid helper source' unless result.success?
      found = []
      nodes(result.value) { |node| found << node if node.is_a?(Prism::DefNode) && node.name == name }
      raise 'ambiguous helper body' unless found.length == 1
      found.first
    end

    def prefix(path, name, replacement)
      method = method_node(path, name)
      edits = [[method.name_loc.start_offset, method.name_loc.end_offset, "tumbler_#{name}"],
               [method.parameters.location.start_offset, method.parameters.location.start_offset, '__tumbler_output, ']]
      if name == :link_to
        tail = method.body.body.last
        raise 'unexpected link_to tail' unless tail.is_a?(Prism::CallNode) && tail.name == :content_tag && tail.receiver.nil?
        edits << [tail.location.start_offset, tail.location.end_offset,
                  "::TumblerClassNative.append_content_tag(__tumbler_output, self, #{tail.arguments.slice}, &block)"]
      else
        count = 0
        nodes(method.body) do |node|
          next unless node.is_a?(Prism::CallNode) && node.name == :content_tag_string && node.receiver&.slice == 'tag_builder'
          count += 1
          edits << [node.location.start_offset, node.location.end_offset,
                    "::TumblerClassNative.append_tag_erb(__tumbler_output, tag_builder, #{node.arguments.slice})"]
        end
        raise 'unexpected content_tag tails' unless count == 2
      end
      code = method.slice.dup
      edits.sort_by(&:first).reverse_each { |start, stop, text| code[(start-method.location.start_offset)...(stop-method.location.start_offset)] = text }
      "module ActionView; module Helpers; module #{replacement};\n::Tumbler::TemplateSinks::Prefix.module_eval do\n#{code}\nend; end; end; end\n"
    end

    def producer_prefix(path)
      method = method_node(path, :content_tag_string)
      tail = method.body.body.last
      interpolation = tail.is_a?(Prism::CallNode) && tail.name == :html_safe && tail.receiver
      raise 'unexpected tag interpolation' unless interpolation.is_a?(Prism::InterpolatedStringNode)
      pieces = interpolation.parts.map do |part|
        if part.is_a?(Prism::StringNode)
          part.unescaped.dump
        elsif part.is_a?(Prism::EmbeddedStatementsNode) && part.statements.body.length == 1
          "::TumblerClassNative.tag_piece(#{part.statements.body.first.slice})"
        else
          raise 'unsupported tag interpolation piece'
        end
      end
      raise 'unexpected tag fragment count' unless pieces.length == 9
      edits = [[method.name_loc.start_offset, method.name_loc.end_offset, 'tumbler_tag_producer'],
               [method.parameters.location.start_offset, method.parameters.location.start_offset, '__tumbler_output, __tumbler_consumer, '],
               [tail.location.start_offset, tail.location.end_offset,
                "::TumblerClassNative.append_tag_parts(__tumbler_output, self, __tumbler_consumer, #{pieces.join(', ')})"]]
      code = method.slice.dup
      edits.sort_by(&:first).reverse_each { |start, stop, text| code[(start-method.location.start_offset)...(stop-method.location.start_offset)] = text }
      "module ActionView; module Helpers; module TagHelper; class TagBuilder;\n::Tumbler::TemplateSinks::ProducerPrefix.module_eval do\n#{code}\nend; end; end; end; end\n"
    end

    class LoweringErubi < ActionView::Template::Handlers::ERB::Erubi
      attr_reader :sites
      def initialize(input, properties={})
        @sites = []
        @original_input, @original_properties = input.dup, properties.dup
        super
      end
      private
      def add_expression(indicator, code)
        parsed = Prism.parse(code)
        node = parsed.success? && parsed.value.statements.body.length == 1 && parsed.value.statements.body.first
        eligible = indicator == '=' && !@escape && !@chain_appends && node.is_a?(Prism::CallNode) &&
          node.receiver.nil? && node.name == :link_to && node.block.nil? && node.arguments&.arguments&.length == 2 &&
          node.arguments.arguments.none? { |arg| arg.is_a?(Prism::SplatNode) || arg.is_a?(Prism::KeywordHashNode) }
        return super unless eligible
        flush_newline_if_pending(src)
        args = node.arguments.arguments.map { |arg| "(#{arg.slice})" }
        @sites << {source: code, arguments: node.arguments.arguments.map(&:slice), consumer: 'OutputBuffer#append=',
                   generated_offset: src.bytesize + 1,
                   escape_proof: 'non-final statement in its enclosing statement list; canonical helper tails guarded at entry'}
        emitted = " ::TumblerClassNative.append_link(#{@bufvar}, self, #{args.join(', ')});"
        src << emitted
        src << "\n" * [code.count("\n") - emitted.count("\n"), 0].max
      end

      def add_postamble(postamble)
        super
        return if @sites.empty?
        parsed = Prism.parse(src)
        discarded = []
        if parsed.success?
          TemplateSinks.nodes(parsed.value) do |node|
            next unless node.is_a?(Prism::StatementsNode)
            node.body[0...-1].each do |statement|
              discarded << statement.location.start_offset if statement.is_a?(Prism::CallNode) && statement.name == :append_link
            end
          end
        end
        # A setter assignment yields its RHS, so an append alone does not prove
        # the producer result dead. Interleaved ERB code can capture a block,
        # begin-expression, or argument result. Reject the whole unit if any
        # selected value is not explicitly discarded by a following statement.
        unless @sites.all? { |site| discarded.include?(site[:generated_offset]) }
          @sites.clear
          @src = ActionView::Template::Handlers::ERB::Erubi.new(@original_input, @original_properties).src.dup
        end
      end
    end

    def compile(template, directory, ruby_producer: false)
      gem 'prism', '1.8.1'
      require Gem::Specification.find_by_name('prism', '1.8.1').full_gem_path + '/lib/prism' unless defined?(Prism::CallNode)
      url = ActionView::Helpers::UrlHelper.instance_method(:link_to).source_location.first
      tag = ActionView::Helpers::TagHelper.instance_method(:content_tag).source_location.first
      raise 'unreviewed Rails helper source' unless Digest::SHA256.file(url).hexdigest == URL_SHA && Digest::SHA256.file(tag).hexdigest == TAG_SHA
      code = "# frozen_string_literal: true\n" + prefix(url, :link_to, 'UrlHelper') + prefix(tag, :content_tag, 'TagHelper')
      code += producer_prefix(tag) if ruby_producer
      code += <<~RUBY
        ::Tumbler::TemplateSinks::Prefix.module_eval do
          def tumbler_link_fallback(output, name, options)
            output.append = link_to(name, options)
          end
          def tumbler_content_fallback(output, name, content, options)
            output.append = content_tag(name, content, options)
          end
        end
      RUBY
      source = File.binread(template).force_encoding(Encoding::UTF_8)
      properties = {escape: false, trim: true}
      frozen_before = ActionView::Template.frozen_string_literal
      variants = {}
      engine = nil
      begin
        [false, true].each do |frozen|
          ActionView::Template.frozen_string_literal = frozen
          engine = LoweringErubi.new(source, properties)
          variants[frozen.to_s] = engine.src
        end
      ensure
        ActionView::Template.frozen_string_literal = frozen_before
      end
      raise 'no eligible consumed link_to expressions' if engine.sites.empty?
      FileUtils.mkdir_p(directory)
      File.write("#{directory}/prefix.rb", code)
      manifest = {schema_version: 1, template_sha256: Digest::SHA256.hexdigest(source), properties: properties,
                  sites: engine.sites, ruby_source_variants: variants, prefix_sha256: Digest::SHA256.hexdigest(code),
                  encoding: source.encoding.name,
                  helper_sha256: {url => URL_SHA, tag => TAG_SHA},
                  producer_execution: ruby_producer ? 'ruby' : 'native',
                  scope: 'precompiled Erubi source and reviewed Ruby helper prefixes; native terminal tag consumer',
                  profitability: 'opt-in allocation-saving region; no CPU win assumed for small tags; no guards shared across callbacks'}
      File.write("#{directory}/template.json", JSON.pretty_generate(manifest)+"\n")
      manifest
    end

    class InstalledErubi < ActionView::Template::Handlers::ERB::Erubi
      class << self
        attr_accessor :plan, :dependencies
      end
      def initialize(input, properties={})
        plan = self.class.plan
        if plan && Digest::SHA256.hexdigest(input) == plan.fetch('template_sha256') &&
            input.encoding.name == plan.fetch('encoding') && properties.transform_keys(&:to_s) == plan.fetch('properties') &&
            self.class.dependencies.all? { |owner, name, original| owner.instance_method(name) == original }
          @src = plan.fetch('ruby_source_variants').fetch((!!ActionView::Template.frozen_string_literal).to_s).freeze
        else
          super
        end
      end
    end

    def install(directory)
      raise 'custom ERB implementation requires its own lowering proof' unless ActionView::Template::Handlers::ERB.erb_implementation == ActionView::Template::Handlers::ERB::Erubi
      plan = JSON.parse(File.read("#{directory}/template.json"))
      raise 'changed generated prefixes' unless Digest::SHA256.file("#{directory}/prefix.rb").hexdigest == plan.fetch('prefix_sha256')
      plan.fetch('helper_sha256').each { |path, hash| raise 'changed helper source' unless Digest::SHA256.file(path).hexdigest == hash }
      load "#{directory}/prefix.rb"
      url_owner, tag_owner = ActionView::Helpers::UrlHelper, ActionView::Helpers::TagHelper
      canonical = lambda do |owner, name, hash|
        ClassLoader.original_body?(owner.instance_method(name), sha256: hash)
      rescue NameError
        false
      end
      url_owner = nil unless canonical.call(url_owner, :link_to, URL_SHA)
      tag_owner = nil unless canonical.call(tag_owner, :content_tag, TAG_SHA)
      output = ActionView::OutputBuffer
      begin
        append = output.instance_method(:<<)
        alias_method = output.instance_method(:append=)
        output = nil unless append.owner == output && alias_method.owner == output &&
          ClassLoader.original_body?(append, sha256: ClassLoader::BUFFER_SOURCE_SHA256) && ClassLoader.vm_body(append) == ClassLoader.vm_body(alias_method)
      rescue NameError
        output = nil
      end
      names = %i[tumbler_link_to tumbler_content_tag tumbler_link_fallback tumbler_content_fallback]
      Prefix.send(:private, *names)
      ActionView::Base.include(Prefix)
      # Capture the callable entries through real ancestry for guarded ordinary
      # dispatch. Module bind_call still clones internal entries; reserve it
      # for a changed private compiler method's captured-body fallback.
      methods = names.map do |name|
        method = ActionView::Base.instance_method(name)
        method.owner == Prefix ? method : Prefix.instance_method(name)
      end
      names.each do |name|
        method = Prefix.instance_method(name)
        raise 'changed compiler prefix body' unless method.owner == Prefix &&
          ClassLoader.original_body?(method, sha256: plan.fetch('prefix_sha256'))
      end
      prefix_class = methods.all? { |method| method.owner == Prefix } ? ActionView::Base : nil
      if plan['producer_execution'] == 'ruby'
        builder = ActionView::Helpers::TagHelper::TagBuilder
        ProducerPrefix.send(:private, :tumbler_tag_producer)
        builder.include(ProducerPrefix)
        producer = builder.instance_method(:tumbler_tag_producer)
        captured = ProducerPrefix.instance_method(:tumbler_tag_producer)
        raise 'changed compiler producer body' unless captured.owner == ProducerPrefix &&
          ClassLoader.original_body?(captured, sha256: plan.fetch('prefix_sha256'))
        methods << (producer.owner == ProducerPrefix ? producer : captured)
        TumblerClassNative.install_template(url_owner, tag_owner, output, methods,
                                           [prefix_class, prefix_class, prefix_class, prefix_class,
                                            producer.owner == ProducerPrefix ? builder : nil])
      else
        TumblerClassNative.install_template(url_owner, tag_owner, output, methods, prefix_class)
      end
      InstalledErubi.plan = plan
      dependencies = CODEGEN_SHA.flat_map do |owner, hash|
        owner.private_instance_methods(false).map do |name|
          method = owner.instance_method(name)
          raise 'custom template code generator requires its own lowering proof' unless method.owner == owner && ClassLoader.original_body?(method, sha256: hash)
          [owner, name, method]
        end
      end
      InstalledErubi.dependencies = dependencies
      ActionView::Template::Handlers::ERB.erb_implementation = InstalledErubi
      plan
    end
  end
end

Tumbler::TemplateSinks.compile(ARGV.fetch(0), ARGV.fetch(1), ruby_producer: ENV['TUMBLER_RUBY_TAG_PREFIX'] == '1') if $PROGRAM_NAME == __FILE__
