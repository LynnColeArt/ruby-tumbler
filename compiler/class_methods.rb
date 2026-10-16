# frozen_string_literal: true
require_relative 'tumbler'
require_relative 'string_append'
require_relative 'tag_sink'
require_relative 'literal_repeat'
require_relative 'array_predicate'
require_relative 'vm_body'

module Tumbler
  # Compile selected instance-method bodies; CRuby still loads the original class.
  # Ruby call-site blocks retain its lexical scope and dispatch/keyword semantics.
  class ClassFrontend < Frontend
    # These core APIs can inspect the calling Ruby lexical/frame context.
    # Keep their call-site Proc even when a target method exists.
    CONTEXT_SENDS = %i[nesting constants class_eval module_eval instance_eval instance_exec].freeze
    attr_reader :sites, :ids, :rejected, :aliases

    def initialize(path, owner: nil, selected: nil, signatures: false)
      super(path)
      @sites, @ids, @rejected = [], [], []
      @wanted_owner, @selected = owner, selected
      @native_signatures = signatures
    end

    def identifier(name)
      @ids.index(name.to_s) || (@ids << name.to_s).length - 1
    end

    def site(source, values, node, kind = nil, send: nil)
      index = @sites.length
      @sites << {source: source, arity: values.length, line: node.location.start_line, send: send, lexical_constant: kind == 'lexical_constant'}
      {site: index, kind: kind, line: node.location.start_line}
    end

    def lexical_constant?(node)
      node.is_a?(Prism::ConstantReadNode) ||
        (node.is_a?(Prism::ConstantPathNode) && (node.parent.nil? || lexical_constant?(node.parent)))
    end

    def block_parameter_supported?(parameter) = @native_signatures && !parameter.name.nil?
    def chilled_literals_supported? = true
    def module_owners_supported? = true
    def predicate_blocks_supported? = true

    # Closed syntax only: no outer locals, writes, nonlocal control flow or
    # implicit method-frame dependencies can enter this copied Ruby block.
    def predicate_block(node)
      block = node.block
      return unless node.equal?(@terminal_predicate) && predicate_blocks_supported? && block.is_a?(Prism::BlockNode) &&
        %i[reject select detect].include?(node.name) && node.receiver &&
        !node.arguments && block.parameters.is_a?(Prism::BlockParametersNode)
      parameters = block.parameters.parameters
      return unless parameters && parameters.requireds.length == 1 &&
        parameters.requireds.first.is_a?(Prism::RequiredParameterNode) &&
        parameters.optionals.empty? && !parameters.rest && parameters.posts.empty? &&
        parameters.keywords.empty? && !parameters.keyword_rest && !parameters.block &&
        block.parameters.locals.empty? && block.body.is_a?(Prism::StatementsNode) && block.body.body.length == 1
      predicate = block.body.body.first
      return unless predicate.is_a?(Prism::CallNode) && predicate.name == :is_a? &&
        !predicate.block && !predicate.safe_navigation? &&
        predicate.receiver.is_a?(Prism::LocalVariableReadNode) && predicate.receiver.depth == 0 &&
        predicate.receiver.name == parameters.requireds.first.name &&
        predicate.arguments&.arguments&.length == 1 && lexical_constant?(predicate.arguments.arguments.first)
      predicate
    end

    def expression(node)
      return super unless node
      case node
      when Prism::StringNode
        return super if node.frozen? || node.mutable? || !chilled_literals_supported?
        encoding = string_encoding(node)
        value = literal(node.unescaped.bytes, encoding, true, node.location.start_line)
        # Let the pinned VM construct the actual chilled object, including
        # debug creation metadata. Octal bytes keep JSON/source encodings apart.
        source = '"' + node.unescaped.bytes.map { |byte| "\\%03o" % byte }.join + '"'
        descriptor = site(source, [], node, 'chilled_literal')
        @sites.last[:chilled_literal] = {encoding: encoding}
        value.merge(descriptor).merge(op: 'chilled_string')
      when Prism::AndNode, Prism::OrNode
        {op: 'logical', kind: node.is_a?(Prism::AndNode) ? 'and' : 'or', left: expression(node.left), right: expression(node.right), line: node.location.start_line}
      when Prism::InstanceVariableReadNode
        {op: 'ivar_read', id: identifier(node.name), line: node.location.start_line}
      when Prism::InstanceVariableWriteNode
        {op: 'ivar_write', id: identifier(node.name), value: expression(node.value), line: node.location.start_line}
      when Prism::SymbolNode
        reject(node, 'only ASCII symbols without NUL supported') unless node.unescaped.ascii_only? && !node.unescaped.include?("\0")
        {op: 'symbol', id: identifier(node.unescaped), line: node.location.start_line}
      when Prism::ConstantReadNode, Prism::ConstantPathNode
        reject(node, 'dynamic constant paths remain in CRuby') unless lexical_constant?(node)
        site(node.location.slice, [], node, 'lexical_constant').merge(op: 'lexical_constant', path: node.location.slice)
      when Prism::CallNode
        predicate = predicate_block(node) if node.block
        forwarding = @native_signatures && node.block.is_a?(Prism::BlockArgumentNode)
        reject(node, 'anonymous block forwarding remains in CRuby') if forwarding && !node.block.expression
        reject(node, 'blocks and safe navigation remain in CRuby') if (node.block && !predicate && !forwarding) || node.safe_navigation?
        reject(node, 'assignment sends remain in CRuby') if node.attribute_write? || node.name.to_s.match?(/\A(?:\w+|\[\])=\z/)
        reject(node, 'frame-dependent/dynamic call remains in CRuby') if %i[binding eval __method__ __callee__ caller caller_locations local_variables require_relative super block_given? proc lambda last_match send public_send __send__].include?(node.name)
        values, arguments, keywords = [], [], []
        positional = 0
        if node.receiver.is_a?(Prism::SelfNode)
          receiver = 'self.'
        elsif node.receiver
          values << expression(node.receiver)
          receiver = '__v0.'
        else
          receiver = ''
        end
        (node.arguments&.arguments || []).each do |arg|
          if arg.is_a?(Prism::KeywordHashNode)
            arg.elements.each do |pair|
              reject(pair, 'keyword splats/dynamic keys remain in CRuby') unless pair.is_a?(Prism::AssocNode) && pair.key.is_a?(Prism::SymbolNode)
              reject(pair, 'only ASCII keyword names without NUL supported') unless pair.key.unescaped.ascii_only? && !pair.key.unescaped.include?("\0")
              arguments << "#{pair.key.unescaped.to_sym.inspect} => __v#{values.length}"
              keywords << identifier(pair.key.unescaped)
              values << expression(pair.value)
            end
          else
            arguments << "__v#{values.length}"
            values << expression(arg)
            positional += 1
          end
        end
        # Ruby syntax supplies the actual keyword flag; use ** only for kw pairs.
        if (node.arguments&.arguments || []).any? { |arg| arg.is_a?(Prism::KeywordHashNode) }
          positional_arguments = arguments.reject { |arg| arg.include?(' => ') }
          keyword_arguments = arguments.select { |arg| arg.include?(' => ') }
          arguments = positional_arguments + ["**{#{keyword_arguments.join(', ')}}"]
        end
        reject(node, 'call sites limited to 16 values') if values.length > 16
        source = node.variable_call? ? node.name.to_s : "#{receiver}#{node.name}(#{arguments.join(', ')})"
        source += ' ' + node.block.location.slice if predicate
        forwarded = expression(node.block.expression) if forwarding
        if forwarding
          source = "#{receiver}#{node.name}(#{(arguments + ["&__v#{values.length}"]).join(', ')})"
          values << forwarded
        end
        reject(node, 'call sites limited to 16 values') if values.length > 16
        descriptor = site(source, values, node, node.name == :html_safe && node.receiver ? 'html_safe' : nil,
             send: predicate || CONTEXT_SENDS.include?(node.name) ? nil :
               {method: identifier(node.name), explicit_receiver: !node.receiver.nil? && !node.receiver.is_a?(Prism::SelfNode),
                positional: positional, keywords: keywords, forwarded_block: forwarding})
        explicit = node.receiver && !node.receiver.is_a?(Prism::SelfNode)
        operands = explicit ? values.drop(1) : values
        if predicate
          constant = expression(predicate.arguments.arguments.first)
          send = site('__v0.is_a?(__v1)', [nil, nil], predicate, send:
            {method: identifier(:is_a?), explicit_receiver: true, positional: 1, keywords: []})
          descriptor[:array_predicate] = {constant: constant[:site], predicate: send[:site]}
        end
        descriptor.merge(op: 'ruby_send', name: node.name.to_s,
          dispatch: explicit ? 'explicit' : node.receiver ? 'self' : 'implicit',
          receiver: explicit ? values[0] : {op: 'self'}, arguments: operands.take(positional),
          keywords: keywords.zip(operands.drop(positional)).map { |key, value| {key: key, value: value} },
          forwarded_block: forwarded, context: !predicate.nil? || forwarding || CONTEXT_SENDS.include?(node.name))
      else
        super
      end
    end

    def compile
      parsed = Prism.parse_file(@path)
      raise Unsupported, 'source parse failed' unless parsed.success?
      @encoding = parsed.source.encoding
      reject_refinements = ->(node) do
        reject(node, 'lexical refinements remain in CRuby') if node.is_a?(Prism::CallNode) && node.name == :using
        node.compact_child_nodes.each { |child| reject_refinements.call(child) }
      end
      reject_refinements.call(parsed.value)
      classes = []
      visit = ->(node, scopes) do
        if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
          path = node.constant_path
          reject(node, 'only simple lexical class/module nesting supported') unless path.is_a?(Prism::ConstantReadNode)
          reject(node, 'class/module rescue bodies remain in CRuby') if node.body && !node.body.is_a?(Prism::StatementsNode)
          scopes += [[node.is_a?(Prism::ClassNode) ? 'class' : 'module', path.name.to_s]]
          classes << [node, scopes] if node.is_a?(Prism::ClassNode) || (@wanted_owner && module_owners_supported?)
          (node.body&.body || []).each { |child| visit.call(child, scopes) }
        end
      end
      parsed.value.statements.body.each { |node| visit.call(node, []) }
      classes.select! { |_, scopes| scopes.map(&:last).join('::') == @wanted_owner } if @wanted_owner
      raise Unsupported, 'select exactly one named lexical class or module' unless classes.length == 1
      klass, @scopes = classes[0]
      @owner = @scopes.map(&:last).join('::')
      methods = []
      definitions = (klass.body&.body || []).grep(Prism::DefNode)
      @aliases = (klass.body&.body || []).grep(Prism::AliasMethodNode).filter_map do |node|
        next unless node.new_name.is_a?(Prism::SymbolNode) && node.old_name.is_a?(Prism::SymbolNode)
        [node.new_name.unescaped, node.old_name.unescaped]
      end.to_h
      raise Unsupported, 'duplicate method definitions remain in CRuby' unless definitions.map(&:name).uniq.length == definitions.length
      definitions.each do |node|
        next if @selected && !@selected.include?(node.name.to_s)
        begin
          @terminal_predicate = node.body.is_a?(Prism::StatementsNode) && node.body.body.length == 1 ? node.body.body.first : nil
          reject(node, 'singleton method remains in CRuby') if node.receiver
          parameters = node.parameters
          if parameters && (parameters.rest || !parameters.posts.empty? || (!parameters.keywords.empty? && !@native_signatures) || parameters.keyword_rest || (parameters.block && !block_parameter_supported?(parameters.block)))
            reject(node, 'only required/optional positional parameters supported')
          end
          required = parameters&.requireds || []
          optional = parameters&.optionals || []
          required.each { |p| reject(p, 'destructured parameters remain in CRuby') unless p.is_a?(Prism::RequiredParameterNode) }
          defaults = optional.map do |p|
            value = expression(p.value)
            reject(p, 'only immediate positional defaults supported') unless %w[nil boolean integer].include?(value[:op])
            value
          end
          keywords = (parameters&.keywords || []).partition { |p| p.is_a?(Prism::RequiredKeywordParameterNode) }.flatten(1)
          keywords.each { |p| reject(p, 'only ASCII keyword parameter names supported') unless p.name.to_s.ascii_only? }
          keyword_defaults = keywords.filter_map do |p|
            next if p.is_a?(Prism::RequiredKeywordParameterNode)
            value = expression(p.value)
            reject(p, 'only immediate keyword defaults supported') unless %w[nil boolean integer].include?(value[:op])
            value
          end
          signature = @native_signatures && (!keywords.empty? || parameters&.block)
          reject(node, 'signature adapter supports at most nine required and nine optional positional parameters') if signature && (required.length > 9 || optional.length > 9)
          names = (required + optional).map { |p| p.name.to_s }
          if signature
            names += keywords.map { |p| p.name.to_s }
            names << parameters.block.name.to_s if parameters.block
          end
          methods << {name: node.name.to_s, parameters: names,
                      required: required.length, defaults: defaults, locals: node.locals.map(&:to_s), block_parameter: parameters&.block&.name&.to_s,
                      body: expression(node.body), line: node.location.start_line}.merge(signature ? {
                        native_signature: true, positional: required.length + optional.length,
                        keywords: keywords.map { |p| p.name.to_s }, keyword_required: keywords.length - keyword_defaults.length,
                        keyword_defaults: keyword_defaults, ruby_parameters: parameters.location.slice} : {})
        rescue Unsupported => e
          @rejected << {name: node.name.to_s, reason: e.message}
        end
      end
      raise Unsupported, 'no supported method bodies' if methods.empty?
      methods
    end

    attr_reader :owner, :scopes
  end

  class ClassLLVM < LLVM
    def initialize(method, index, optimize, continuation = nil)
      super(method, index)
      @optimize, @continuation = optimize, continuation
    end

    def self_used?(_value) = true

    def expression(node)
      return continuation(node) if @continuation && node.equal?(@method[:body])
      case node[:op]
      when 'logical'
        result = allocate
        left = expression(node[:left])
        store(result, load(left))
        truth, bit = temp, temp
        emit "#{truth} = call i32 @tumbler_truthy(i64 #{load(left)})"
        emit "#{bit} = icmp ne i32 #{truth}, 0"
        release(left)
        rhs, done = label, label
        targets = node[:kind] == 'and' ? [rhs, done] : [done, rhs]
        emit "br i1 #{bit}, label %#{targets[0]}, label %#{targets[1]}"
        block(rhs)
        right = expression(node[:right])
        store(result, load(right))
        release(right)
        emit "br label %#{done}"
        block(done)
        result
      when 'ivar_read'
        helper('class_ivar_get', "i64 #{load(@self_slot)}, i32 #{node[:id]}")
      when 'ivar_write'
        value = expression(node[:value])
        result = helper('class_ivar_set', "i64 #{load(@self_slot)}, i32 #{node[:id]}, i64 #{load(value)}")
        release(value)
        result
      when 'symbol'
        helper('class_symbol', "i32 #{node[:id]}")
      when 'bridge'
        fused = @optimize && %w[html_safe tag_sink_html].include?(node[:kind]) && node[:values].length == 1 && node[:values][0][:op] == 'interpolate'
        children = fused ? node[:values][0][:parts] : node[:values]
        arguments = children.map { |child| expression(child) }
        name = "@class_args_#{@index}_#{@constants.length}"
        @constants << "#{name} = private constant [#{[arguments.length, 1].max} x i32] [#{(arguments.empty? ? [0] : arguments).map { |s| "i32 #{s}" }.join(', ')}]"
        sink = node[:kind] == 'tag_sink_html'
        extra = sink ? ", i64 #{load(@slots.fetch(node[:destination]))}, i64 #{load(@slots.fetch(node[:consumer]))}" : ''
        result = helper(sink ? 'class_tag_sink_interpolate' : fused ? 'class_safe_interpolate' : 'class_bridge',
                        "i64 #{load(@self_slot)}, i32 #{node[:site]}, ptr %slots, i32 #{arguments.length}, ptr #{name}#{extra}")
        arguments.each { |arg| release(arg) }
        result
      else
        super
      end
    end

    def continuation(node)
      node[:body].take(@continuation.start).each { |child| release(expression(child)) }
      result = allocate
      attempt = helper("class_region_#{@continuation.index}", "i64 #{load(@self_slot)}, ptr %slots")
      value = load(attempt)
      status, bit = temp, temp
      emit "#{status} = call i32 @class_region_succeeded(i64 #{value})"
      emit "#{bit} = icmp ne i32 #{status}, 0"
      release(attempt)
      yes, no, done = label, label, label
      emit "br i1 #{bit}, label %#{yes}, label %#{no}"
      block(yes)
      store(result, value)
      emit "br label %#{done}"
      block(no)
      # This suffix shares the prefix's locals and roots. It never re-enters the
      # method wrapper or evaluates a prefix statement after a failed attempt.
      fallback = expression({op: 'sequence', body: node[:body].drop(@continuation.start)})
      store(result, load(fallback))
      release(fallback)
      emit "br label %#{done}"
      block(done)
      result
    end
  end

  class ClassBuild < Build
    PREDICATE_LAYOUT_LIBRARY_SHA256 = '99a0f56297c9b5f39b0fc75119e74842e49685a370aaa9acaa5399cb51d675f0'

    def compile(source, output, optimize: false, owner: nil, selected: nil, direct_calls: true, lexical_constants: false, frame_roots: false, direct_shadow: false, ordinary_calls: false, string_append: false, string_append_control: false, aliases: {}, tag_sink: false, tag_sink_fusion: false, literal_repeat: false, array_predicate: false, binding_cache: false, predicate_guards: false, predicate_ids: false, predicate_each_guard: true)
      raise Unsupported, 'requires 64-bit CRuby 4.0.7' unless RUBY_ENGINE == 'ruby' && RUBY_VERSION == '4.0.7' && [0].pack('J').bytesize == 8
      front = ClassFrontend.new(source, owner: owner, selected: selected, signatures: ENV['TUMBLER_CLASS_SIGNATURES'] == '1')
      block_dispatch = ENV['TUMBLER_BLOCK_DISPATCH'] == '1'
      private_block_dispatch = block_dispatch && ENV['TUMBLER_PRIVATE_BLOCK_DISPATCH'] == '1'
      pipeline = SemanticPipeline.new(front.compile, backend: :class)
      methods = pipeline.lower
      methods.each_with_index do |m, i|
        m[:ruby_entry] = "__tumbler_entry_#{Digest::SHA256.hexdigest(File.expand_path(output))[0, 16]}_#{i}" if m[:native_signature] && m[:block_parameter]
      end
      aliases.each do |name, target|
        raise Unsupported, "alias must occur in source and target a compiled body: #{name}" unless
          front.aliases[name] == target && methods.any? { |method| method[:name] == target }
      end
      raise Unsupported, 'tag sink requires safe interpolation and cannot combine append entry or aliases' if
        tag_sink && (!optimize || string_append || string_append_control || !aliases.empty?)
      sink_plan = TagSink.new(methods, front.owner, source) if tag_sink
      append_paths = pipeline.methods.map { |method| StringAppend.new(method) }
      repeat_paths = pipeline.methods.map { |method| LiteralRepeat.new(method) }
      predicate_paths = pipeline.methods.map { |method| ArrayPredicate.new(method) }
      predicate_originals = predicate_paths.any?(&:closed?)
      raise Unsupported, 'predicate and tag-sink entries require separate units' if tag_sink && predicate_originals
      append_entry = string_append || string_append_control
      original_entries = append_entry || predicate_originals || methods.any? { |m| m[:native_signature] }
      fast_paths, typed_paths = pipeline.integer_paths, pipeline.typed_paths
      continuations = pipeline.continuations.compact
      generators = methods.each_with_index.map { |m, i| ClassLLVM.new(m, i, optimize, pipeline.continuations[i]) }
      sink_generator = ClassLLVM.new(sink_plan.method, sink_plan.index, true) if sink_plan
      bridge = native_lookup_bridge(block_dispatch || predicate_guards || binding_cache || array_predicate || literal_repeat || optimize || (pipeline.enabled? && typed_paths.any?(&:eligible?)) || continuations.any? { |plan| plan.typed.eligible? })
      predicate_layout = bridge[:library_sha256] == PREDICATE_LAYOUT_LIBRARY_SHA256 && ENV['TUMBLER_PREDICATE_LAYOUT_DISABLED_FOR_TEST'] != '1'
      if bridge[:available]
        library = File.realpath(File.join(RbConfig::CONFIG.fetch('libdir'), RbConfig::CONFIG.fetch('LIBRUBY_SO')))
        symbol = /^([0-9a-f]+) [Tt] rb_public_const_defined_from$/.match(command('nm', library))
        if symbol
          bridge[:offsets]['rb_public_const_defined_from'] = symbol[1].to_i(16)
        else
          bridge = {available: false, reason: 'runtime has no public-constant visibility probe'}
        end
        clone = /^([0-9a-f]+) [Tt] rb_method_entry_clone$/.match(command('nm', library))
        bridge[:offsets]['rb_method_entry_clone'] = clone[1].to_i(16) if array_predicate && clone && bridge[:available] && predicate_layout
        callable = /^([0-9a-f]+) [Tt] rb_callable_method_entry$/.match(command('nm', library))
        bridge[:offsets]['rb_callable_method_entry'] = callable[1].to_i(16) if predicate_guards && callable && bridge[:available] && predicate_layout
        ancestor = /^([0-9a-f]+) [Tt] rb_class_search_ancestor$/.match(command('nm', library))
        bridge[:offsets]['rb_class_search_ancestor'] = ancestor[1].to_i(16) if binding_cache && ancestor && bridge[:available]
        weakmap = /^([0-9a-f]+) [DdRr] weakmap_type$/.match(command('nm', library))
        bridge[:offsets]['weakmap_type'] = weakmap[1].to_i(16) if binding_cache && weakmap && bridge[:available]
        trace = /^([0-9a-f]+) [Bb] ruby_vm_event_enabled_global_flags$/.match(command('nm', library))
        bridge[:offsets]['trace_history'] = trace[1].to_i(16) if trace && bridge[:available]
      end
      out = File.expand_path(output)
      FileUtils.mkdir_p(out)
      declarations = DECLARATIONS + <<~LLVM
        declare i64 @class_ivar_get(i64, i32)
        declare i64 @class_ivar_set(i64, i32, i64)
        declare i64 @class_symbol(i32)
        declare i64 @class_bridge(i64, i32, ptr, i32, ptr)
        declare i64 @class_safe_interpolate(i64, i32, ptr, i32, ptr)
        declare i64 @class_tag_sink_interpolate(i64, i32, ptr, i32, ptr, i64, i64)
        declare i32 @class_region_succeeded(i64)
      LLVM
      declarations += continuations.map(&:declaration).join
      specializations = pipeline.enabled? ? fast_paths.map(&:compile).join("\n") + typed_paths.map(&:compile).join("\n") : ''
      specializations += continuations.map(&:compile).join("\n")
      File.write("#{out}/methods.ll", declarations + (generators + [sink_generator].compact).map(&:compile).join("\n") + specializations)
      File.write("#{out}/semantic-ir.json", JSON.pretty_generate(pipeline.report.merge(literals: front.literals,
        identifiers: front.ids, sites: front.sites, scopes: front.scopes, tag_sink: sink_plan&.report), max_nesting: false) + "\n")
      bytes = bridge.fetch(:expected_build_id, '00' * 20).scan(/../).map { |b| "0x#{b}" }.join(', ')
      prefix = <<~C
        #define _GNU_SOURCE
        #include <ruby.h>
        #define TUMBLER_LITERAL_COUNT #{[front.literals.length, 1].max}
        #define TUMBLER_METHOD_COUNT #{methods.length}
        #define TUMBLER_CALL_COUNT #{methods.length}
        #define TUMBLER_LOOKUP_ENABLED #{bridge[:available] ? 1 : 0}
        #define TUMBLER_LOOKUP_OFFSET #{bridge.dig(:offsets, 'rb_method_entry') || 0}UL
        #define TUMBLER_LOOKUP_ANCHOR #{bridge.dig(:offsets, 'rb_method_boundp') || 0}UL
        #define TUMBLER_PUBLIC_CONST_OFFSET #{bridge.dig(:offsets, 'rb_public_const_defined_from') || 0}UL
        #define TUMBLER_PREDICATE_IDS #{predicate_ids ? 1 : 0}
        #define TUMBLER_PREDICATE_GUARDS #{predicate_guards ? 1 : 0}
        #define TUMBLER_PREDICATE_EACH_GUARD #{predicate_each_guard ? 1 : 0}
        #define TUMBLER_ENTRY_CLONE_OFFSET #{bridge.dig(:offsets, 'rb_method_entry_clone') || 0}UL
        #define TUMBLER_CALLABLE_OFFSET #{bridge.dig(:offsets, 'rb_callable_method_entry') || 0}UL
        #define TUMBLER_BINDING_CACHE #{binding_cache ? 1 : 0}
        #define TUMBLER_WEAKMAP_TYPE_OFFSET #{bridge.dig(:offsets, 'weakmap_type') || 0}UL
        #define TUMBLER_ANCESTOR_OFFSET #{bridge.dig(:offsets, 'rb_class_search_ancestor') || 0}UL
        #define TUMBLER_TRACE_HISTORY_OFFSET #{bridge.dig(:offsets, 'trace_history') || 0}UL
        static const unsigned char tumbler_expected_build_id[] = {#{bytes}};
        static VALUE literal_values[TUMBLER_LITERAL_COUNT];
        static ID class_ids[#{[front.ids.length, 1].max}];
        static VALUE class_sites[#{[front.sites.length, 1].max}];
        #define TUMBLER_LEXICAL_CONSTANTS #{lexical_constants ? 1 : 0}
        #define TUMBLER_FRAME_ROOTS #{frame_roots ? 1 : 0}
        #define TUMBLER_DIRECT_SHADOW #{direct_shadow ? 1 : 0}
        #define TUMBLER_ORDINARY_CALLS #{ordinary_calls ? 1 : 0}
        static const int class_lexical_sites[] = {#{front.sites.empty? ? '0' : front.sites.map { |s| s[:lexical_constant] ? '1' : '0' }.join(', ')}};
        static const int class_literal_sites[] = {#{front.sites.empty? ? '0' : front.sites.map { |s| s[:chilled_literal] ? '1' : '0' }.join(', ')}};
        #define TUMBLER_TAG_SINK_FUSION #{tag_sink_fusion ? 1 : 0}
        #define TUMBLER_DIRECT_CALLS #{direct_calls ? 1 : 0}
        #define TUMBLER_BLOCK_DISPATCH #{block_dispatch ? 1 : 0}
        #define TUMBLER_PRIVATE_BLOCK_DISPATCH #{private_block_dispatch ? 1 : 0}
        #define TUMBLER_RUBY_ENTRIES #{methods.any? { |m| m[:ruby_entry] } ? 1 : 0}
        struct class_send_site { int method, explicit_receiver, positional, keywords, forwarded_block; int keys[16]; };
        static const struct class_send_site class_sends[] = {
          #{front.sites.map { |s| d = s[:send]; d ? "{#{d[:method]}, #{d[:explicit_receiver] ? 1 : 0}, #{d[:positional]}, #{d[:keywords].length}, #{d[:forwarded_block] ? 1 : 0}, {#{d[:keywords].empty? ? '0' : d[:keywords].join(', ')}}}" : '{-1, 0, 0, 0, 0, {0}}' }.join(",\n")}
        };
      C
      wrappers = methods.each_with_index.map do |m, i|
        param_slots = m[:parameters].map { |name| m[:locals].index(name) }
        positional = m.fetch(:positional, m[:parameters].length)
        argument_count = 'argc'
        prepare = "rb_check_arity(argc, #{m[:required]}, #{positional});\nfor (int j = 0; j < argc; j++) values[j] = argv[j];"
        if m[:native_signature] && !m[:keywords].empty?
          scans = positional.times.map { |j| "&values[#{j}]" } + ['&keywords']
          keys = m[:keywords].map { |name| "rb_intern(#{name.to_json})" }.join(', ')
          prepare = <<~C
            int positional_arity = argc - (rb_keyword_given_p() ? 1 : 0);
            if (positional_arity < #{m[:required]} || positional_arity > #{positional}) {
              class_signature_arity_fallbacks++;
              return class_original_body(self, argc, argv, #{i});
            }
            VALUE keywords = Qnil;
            int positional_count = rb_scan_args_kw(RB_SCAN_ARGS_PASS_CALLED_KEYWORDS, argc, argv,
              "#{m[:required]}#{m[:defaults].length}:", #{scans.join(', ')});
            ID keyword_ids[] = {#{keys}};
            rb_get_kwargs(keywords, keyword_ids, #{m[:keyword_required]}, #{m[:keyword_defaults].length}, values + #{positional});
          C
          argument_count = 'positional_count'
        end
        defaults = m[:defaults].each_with_index.map do |d, j|
          value = d[:op] == 'nil' ? 'Qnil' : d[:op] == 'boolean' ? (d[:value] ? 'Qtrue' : 'Qfalse') : "LL2NUM(#{d[:value]})"
          "if (#{argument_count} <= #{m[:required] + j}) values[#{m[:required] + j}] = #{value};"
        end.join("\n")
        if m[:native_signature]
          defaults += m[:keyword_defaults].each_with_index.map do |d, j|
            position = positional + m[:keyword_required] + j
            value = d[:op] == 'nil' ? 'Qnil' : d[:op] == 'boolean' ? (d[:value] ? 'Qtrue' : 'Qfalse') : "LL2NUM(#{d[:value]})"
            "\nif (values[#{position}] == Qundef) values[#{position}] = #{value};"
          end.join
          defaults += "\nvalues[#{m[:parameters].length - 1}] = rb_block_given_p() ? rb_block_proc() : Qnil;" if m[:block_parameter]
        end
        if m[:ruby_entry]
          # Ruby's &parameter preserves Proc subclasses. rb_block_proc instead
          # duplicates them as base Proc, so receive normalized values as data.
          prepare = "rb_check_arity(argc, #{m[:parameters].length + 1}, #{m[:parameters].length + 1});\nself = argv[0];\nfor (int j = 0; j < #{m[:parameters].length}; j++) values[j] = argv[j + 1];"
          defaults = ''
        end
        typed_entry = pipeline.enabled? ? typed_paths[i].entry(argc: m[:parameters].length.to_s, argv: 'values',
          receiver_guard: 'class_capture_enabled', method_guard: 'class_same_method', success: 'class_typed_count++;') : ''
        fast_entry = if pipeline.enabled? && fast_paths[i].eligible?
          <<~C
            if (tumbler_fast_eligible(#{m[:parameters].length}, values, #{fast_paths[i].mask})) {
              long arguments[#{[m[:parameters].length, 1].max}];
              for (int j = 0; j < #{m[:parameters].length}; ++j) arguments[j] = FIX2LONG(values[j]);
              VALUE result;
              if (tumbler_fast_body_#{i}(arguments, &result)) { class_integer_count++; return result; }
            }
          C
        else ''
        end
        <<~C
          #{pipeline.enabled? ? typed_paths[i].declaration : ''}
          #{pipeline.enabled? && fast_paths[i].eligible? ? "extern int tumbler_fast_body_#{i}(long *, VALUE *);" : ''}
          extern VALUE tumbler_body_#{i}(VALUE *, VALUE);
          static VALUE entry_#{i}(int argc, VALUE *argv, VALUE self) {
            VALUE values[#{[m[:parameters].length, 1].max}];
            #{prepare}
            #{defaults}
            #{literal_repeat && pipeline.enabled? ? repeat_paths[i].entry : ''}
            #{array_predicate && pipeline.enabled? ? predicate_paths[i].entry : ''}
            #{append_entry ? append_paths[i].entry(index: i, enabled: string_append) : ''}
            #{typed_entry}
            #{fast_entry}
            #{predicate_paths[i].closed? ? m[:ruby_entry] ? "return class_original_normalized(self, values, #{positional}, #{m[:keywords].length}, #{m[:parameters].length - 1}, #{i}, (const char *[]){#{m[:keywords].empty? ? 'NULL' : m[:keywords].map(&:to_json).join(', ')}});" : "return class_original_predicate(self, argc, argv, #{i});" : ''}
            VALUE slots[#{[generators[i].slot_count, 1].max}];
            static const size_t positions[] = {#{param_slots.empty? ? '0' : param_slots.join(', ')}};
            struct tumbler_frame frame = {slots, #{generators[i].slot_count}, 0,
              values, #{m[:parameters].length}, positions, tumbler_body_#{i}, self};
            for (size_t j = 0; j < frame.count; j++) slots[j] = Qnil;
            #{frame_roots ? 'struct class_root_frame rooted = {&frame, NULL, NULL, 0}; return rb_ensure(class_root_execute, (VALUE)&rooted, class_root_cleanup, (VALUE)&rooted);' : 'return rb_ensure(tumbler_execute, (VALUE)&frame, tumbler_cleanup, (VALUE)&frame);'}
          }
        C
      end.join("\n")
      if sink_plan
        positions = sink_plan.method[:parameters].map { |name| sink_plan.method[:locals].index(name) }
        wrappers += <<~C
          extern VALUE tumbler_body_#{sink_plan.index}(VALUE *, VALUE);
          static VALUE class_append_tag_with(int argc, VALUE *argv, VALUE mod, ID consumer) {
            (void)mod;
            rb_check_arity(argc, 5, 6);
            VALUE output = argv[0], builder = argv[1];
            if (CLASS_OF(builder) != class_tag_owner || !class_same_method(builder, 0) ||
                !rb_method_boundp(CLASS_OF(builder), tumbler_method_ids[0], 3)) {
              class_tag_entry_fallbacks++;
              volatile VALUE result = rb_funcallv_public(builder, tumbler_method_ids[0], argc - 2, argv + 2);
              VALUE appended = rb_funcallv_public(output, consumer, 1, (const VALUE *)&result);
              RB_GC_GUARD(result);
              return appended;
            }
            if (class_template_producer_installed) {
              VALUE args[] = {builder, output, ID2SYM(consumer), argv[2], argv[3], argv[4], argc == 6 ? argv[5] : Qtrue};
              return class_template_invoke(4, 7, args);
            }
            VALUE values[] = {argv[2], argv[3], argv[4], argc == 6 ? argv[5] : Qtrue, output, ID2SYM(consumer)};
            VALUE slots[#{sink_generator.slot_count}];
            static const size_t positions[] = {#{positions.join(', ')}};
            struct tumbler_frame frame = {slots, #{sink_generator.slot_count}, 0,
              values, 6, positions, tumbler_body_#{sink_plan.index}, builder};
            for (size_t j = 0; j < frame.count; j++) slots[j] = Qnil;
            struct class_root_frame rooted = {&frame, NULL, NULL, 0};
            return rb_ensure(class_root_execute, (VALUE)&rooted, class_root_cleanup, (VALUE)&rooted);
          }
          static VALUE class_append_tag(int argc, VALUE *argv, VALUE mod) {
            return class_append_tag_with(argc, argv, mod, rb_intern("<<"));
          }
          static VALUE class_append_tag_erb(int argc, VALUE *argv, VALUE mod) {
            return class_append_tag_with(argc, argv, mod, rb_intern("append="));
          }
          static VALUE class_tag_piece(VALUE mod, VALUE value) {
            (void)mod;
            return tumbler_stringify(value);
          }
          static VALUE class_append_tag_parts(int argc, VALUE *argv, VALUE mod) {
            (void)mod;
            rb_check_arity(argc, 12, 12);
            if (!SYMBOL_P(argv[2])) rb_raise(rb_eTypeError, "expected consumer symbol");
            for (int i = 3; i < argc; ++i) Check_Type(argv[i], T_STRING);
            static const int indices[] = {0, 1, 2, 3, 4, 5, 6, 7, 8};
            return class_tag_sink_interpolate(argv[1], #{sink_plan.method.dig(:body, :body).last[:site]}, argv + 3, 9, indices, argv[0], argv[2]);
          }
        C
      end
      install = methods.each_with_index.map do |m, i|
        m[:ruby_entry] ? "rb_define_singleton_method(mod, #{m[:ruby_entry].to_json}, entry_#{i}, -1);" :
          "rb_define_method(owner, #{m[:name].to_json}, entry_#{i}, -1);\nclass_capture_method(owner, #{i});"
      end.join("\n")
      install += "\n" + aliases.map { |name, target| "rb_define_alias(owner, #{name.to_json}, #{target.to_json});" }.join("\n")
      pool = front.literals.each_with_index.map do |literal, i|
        escaped = literal[:bytes].map { |b| "\\%03o" % b }.join
        <<~C
          literal_values[#{i}] = rb_str_to_interned_str(rb_enc_str_new("#{escaped}", #{literal[:bytes].length}, rb_enc_find(#{literal[:encoding].to_json})));
          rb_gc_register_address(&literal_values[#{i}]);
          literal_metadata[#{i}].length = RSTRING_LEN(literal_values[#{i}]);
          literal_metadata[#{i}].encoding = rb_enc_get(literal_values[#{i}]);
          literal_metadata[#{i}].dummy = rb_enc_dummy_p(literal_metadata[#{i}].encoding);
          literal_metadata[#{i}].range = rb_enc_str_coderange(literal_values[#{i}]);
        C
      end.join("\n")
      runtime = prefix + File.read(File.expand_path('../runtime/native.c', __dir__)) +
                File.read(File.expand_path('../runtime/method_lookup.c', __dir__)) +
                File.read(File.expand_path('../runtime/class_methods.c', __dir__)) +
                File.read(File.expand_path('../runtime/literal_repeat.c', __dir__)) +
                File.read(File.expand_path('../runtime/binding_cache.c', __dir__)) +
                File.read(File.expand_path('../runtime/predicate_guards.c', __dir__)) +
                File.read(File.expand_path('../runtime/array_predicate.c', __dir__)) + continuations.map(&:definition).join("\n") + wrappers + <<~C
        static VALUE class_install(VALUE mod, VALUE owner, VALUE sites, VALUE safe_class#{tag_sink ? ', VALUE sink_class' : original_entries ? ', VALUE originals' : ''}) {
          (void)mod;
          Check_Type(sites, T_ARRAY);
          if (RARRAY_LEN(sites) != #{front.sites.length}) rb_raise(rb_eArgError, "site count mismatch");
          for (int i = 0; i < #{front.sites.length}; i++) { class_sites[i] = rb_ary_entry(sites, i); rb_gc_register_address(&class_sites[i]); }
          class_prepare_safe(safe_class);
          #{original_entries ? 'class_prepare_originals(originals);' : ''}
          class_prepare_capture(owner);
          dl_iterate_phdr(class_find_trace_history, NULL);
          #{array_predicate && pipeline.enabled? ? 'class_prepare_predicate_guards();' : ''}
          #{original_entries && binding_cache ? 'class_prepare_binding_cache(owner, originals);' : ''}
          #{tag_sink ? 'class_prepare_tag_sink(owner, sink_class);' : ''}
          #{install}
          return owner;
        }
        static VALUE class_stats(VALUE mod) {
          (void)mod;
          VALUE result = rb_hash_new();
          rb_hash_aset(result, ID2SYM(rb_intern("fused")), ULONG2NUM(class_fused_count));
          rb_hash_aset(result, ID2SYM(rb_intern("fallback")), ULONG2NUM(class_fallback_count));
          rb_hash_aset(result, ID2SYM(rb_intern("direct_calls")), ULONG2NUM(class_direct_count));
          rb_hash_aset(result, ID2SYM(rb_intern("context_calls")), ULONG2NUM(class_context_count));
          rb_hash_aset(result, ID2SYM(rb_intern("lexical_calls")), ULONG2NUM(class_lexical_count));
          rb_hash_aset(result, ID2SYM(rb_intern("chilled_literals")), ULONG2NUM(class_literal_count));
          rb_hash_aset(result, ID2SYM(rb_intern("literal_repeats")), ULONG2NUM(class_literal_repeat_count));
          rb_hash_aset(result, ID2SYM(rb_intern("array_predicates")), ULONG2NUM(class_array_predicate_count));
          rb_hash_aset(result, ID2SYM(rb_intern("original_predicate_bodies")), ULONG2NUM(class_original_predicate_count));
          rb_hash_aset(result, ID2SYM(rb_intern("predicate_guard_lookups")), ULONG2NUM(class_predicate_guard_lookups));
          rb_hash_aset(result, ID2SYM(rb_intern("predicate_guard_available")), class_predicate_lookup ? Qtrue : Qfalse);
          rb_hash_aset(result, ID2SYM(rb_intern("signature_arity_fallbacks")), ULONG2NUM(class_signature_arity_fallbacks));
          rb_hash_aset(result, ID2SYM(rb_intern("block_public_calls")), ULONG2NUM(class_block_public_calls));
          rb_hash_aset(result, ID2SYM(rb_intern("block_private_calls")), ULONG2NUM(class_block_private_calls));
          rb_hash_aset(result, ID2SYM(rb_intern("block_sender_available")), NIL_P(class_block_sender) ? Qfalse : Qtrue);
          rb_hash_aset(result, ID2SYM(rb_intern("binding_cache_hits")), ULONG2NUM(class_binding_hits));
          rb_hash_aset(result, ID2SYM(rb_intern("binding_cache_misses")), ULONG2NUM(class_binding_misses));
          rb_hash_aset(result, ID2SYM(rb_intern("binding_cache_enabled")), class_binding_enabled ? Qtrue : Qfalse);
          rb_hash_aset(result, ID2SYM(rb_intern("predicate_builtin_items")), ULONG2NUM(class_predicate_builtin_items));
          rb_hash_aset(result, ID2SYM(rb_intern("predicate_dynamic_items")), ULONG2NUM(class_predicate_dynamic_items));
          rb_hash_aset(result, ID2SYM(rb_intern("root_entries")), ULONG2NUM(class_root_entries));
          rb_hash_aset(result, ID2SYM(rb_intern("active_frames")), ULONG2NUM(class_active_frames));
          rb_hash_aset(result, ID2SYM(rb_intern("peak_frames")), ULONG2NUM(class_peak_frames));
          rb_hash_aset(result, ID2SYM(rb_intern("ordinary_calls")), ULONG2NUM(class_ordinary_count));
          rb_hash_aset(result, ID2SYM(rb_intern("keyword_api_calls")), ULONG2NUM(class_keyword_api_count));
          rb_hash_aset(result, ID2SYM(rb_intern("ancestor_arrays")), ULONG2NUM(class_ancestor_count));
          rb_hash_aset(result, ID2SYM(rb_intern("shadow_checks")), ULONG2NUM(class_shadow_count));
          rb_hash_aset(result, ID2SYM(rb_intern("typed_regions")), ULONG2NUM(class_typed_count));
          rb_hash_aset(result, ID2SYM(rb_intern("integer_regions")), ULONG2NUM(class_integer_count));
          rb_hash_aset(result, ID2SYM(rb_intern("continuation_attempts")), ULONG2NUM(class_continuation_attempts));
          rb_hash_aset(result, ID2SYM(rb_intern("continuation_typed")), ULONG2NUM(class_continuation_typed));
          rb_hash_aset(result, ID2SYM(rb_intern("continuation_integer")), ULONG2NUM(class_continuation_integer));
          rb_hash_aset(result, ID2SYM(rb_intern("continuation_strings")), ULONG2NUM(class_continuation_strings));
          rb_hash_aset(result, ID2SYM(rb_intern("continuation_materialized")), ULONG2NUM(class_continuation_materialized));
          rb_hash_aset(result, ID2SYM(rb_intern("continuation_appended")), ULONG2NUM(class_continuation_appended));
          rb_hash_aset(result, ID2SYM(rb_intern("tag_sink_attempts")), ULONG2NUM(class_tag_sink_attempts));
          rb_hash_aset(result, ID2SYM(rb_intern("tag_sink_commits")), ULONG2NUM(class_tag_sink_commits));
          rb_hash_aset(result, ID2SYM(rb_intern("tag_sink_fallbacks")), ULONG2NUM(class_tag_sink_fallbacks));
          rb_hash_aset(result, ID2SYM(rb_intern("tag_entry_fallbacks")), ULONG2NUM(class_tag_entry_fallbacks));
          class_template_stats(result);
          rb_hash_aset(result, ID2SYM(rb_intern("continuation_fallbacks")), ULONG2NUM(class_continuation_fallbacks));
          rb_hash_aset(result, ID2SYM(rb_intern("string_appends")), ULONG2NUM(class_string_appends));
          rb_hash_aset(result, ID2SYM(rb_intern("string_append_fallbacks")), ULONG2NUM(class_string_append_fallbacks));
          rb_hash_aset(result, ID2SYM(rb_intern("original_append_bodies")), ULONG2NUM(class_original_append_bodies));
          return result;
        }
        RUBY_FUNC_EXPORTED void Init_tumbler_class(void) {
          tumbler_init_operators();
          #{pool}
          #{front.ids.each_with_index.map { |name, i| "class_ids[#{i}] = rb_intern(#{name.to_json});" }.join("\n")}
          #{methods.each_with_index.map { |m, i| "tumbler_method_ids[#{i}] = rb_intern(#{m[:name].to_json});" }.join("\n")}
          class_prepare_executor();
          class_prepare_roots();
          VALUE mod = rb_define_module("TumblerClassNative");
          rb_define_singleton_method(mod, "install", class_install, #{tag_sink || original_entries ? 4 : 3});
          #{tag_sink ? 'rb_define_singleton_method(mod, "append_tag", class_append_tag, -1); rb_define_singleton_method(mod, "append_tag_erb", class_append_tag_erb, -1); rb_define_singleton_method(mod, "tag_piece", class_tag_piece, 1); rb_define_singleton_method(mod, "append_tag_parts", class_append_tag_parts, -1); class_define_template_api(mod);' : ''}
          rb_define_singleton_method(mod, "stats", class_stats, 0);
        }
      C
      File.write("#{out}/runtime.c", runtime)
      headers = %w[rubyhdrdir rubyarchhdrdir].flat_map { |key| ['-I', RbConfig::CONFIG.fetch(key)] }
      command('clang', '-O1', '-fPIC', '-fvisibility=hidden', '-emit-llvm', '-c', *headers, "#{out}/runtime.c", '-o', "#{out}/runtime.bc")
      command('llvm-link', "#{out}/runtime.bc", "#{out}/methods.ll", '-o', "#{out}/linked.bc")
      command('opt', '-passes=default<O3>', '-S', "#{out}/linked.bc", '-o', "#{out}/optimized.ll")
      command('clang', '-O3', '-fPIC', '-fuse-ld=lld', '-shared', "#{out}/optimized.ll", '-o', "#{out}/tumbler_class.so")
      # Store VM bodies from the untouched source to reject stale/redefined installs.
      iseqs = []
      collect = ->(v) do
        if v.is_a?(Array)
          iseqs << v if v[0] == 'YARVInstructionSequence/SimpleDataFormat' && v[9] == :method
          v.each { |child| collect.call(child) }
        elsif v.is_a?(Hash)
          v.each_value { |child| collect.call(child) }
        end
      end
      collect.call(RubyVM::InstructionSequence.compile_file(source).to_a)
      expected = methods.to_h do |m|
        candidates = iseqs.select { |a| a[5] == m[:name] && a[8] == m[:line] }
        raise Unsupported, "ambiguous VM body #{m[:name]}" unless candidates.length == 1
        [m[:name], VMBody.canonical(candidates[0][10..13])]
      end
      File.binwrite("#{out}/expected.marshal", Marshal.dump(expected))
      File.write("#{out}/manifest.json", JSON.pretty_generate({schema_version: 1, ruby: RUBY_DESCRIPTION, prism: Prism::VERSION,
        ruby_abi: [RUBY_ENGINE, RUBY_VERSION, RUBY_PATCHLEVEL, RUBY_REVISION, RUBY_PLATFORM, [0].pack('J').bytesize],
        owner: front.owner, scopes: front.scopes, methods: methods.map { |m| m.slice(:name, :line, :required, :parameters, :native_signature, :positional, :keywords, :keyword_required, :block_parameter, :ruby_entry, :ruby_parameters) },
        sites: front.sites, rejected: front.rejected, aliases: aliases, source_sha256: Digest::SHA256.file(source).hexdigest,
        original_bodies: original_entries, binding_cache: {enabled: binding_cache, storage: 'weak keys and weak private payloads; live class/ancestor guard; disabled after tracing'},
        block_dispatch: {enabled: block_dispatch, private_calls: private_block_dispatch, strategy: 'live visibility; actual Proc/nil; captured builtin sender for implicit calls; context fallback after tracing'},
        string_append: {enabled: string_append, original_entry: append_entry, paths: append_entry ? append_paths.filter_map(&:report) : []},
        tag_sink: sink_plan&.report&.merge(fusion_enabled: tag_sink_fusion),
        safe_interpolation: optimize, direct_calls: direct_calls, lexical_constants: lexical_constants, frame_roots: frame_roots,
        direct_shadow: direct_shadow, ordinary_calls: ordinary_calls,
        literal_repeat: {enabled: literal_repeat && pipeline.enabled?, paths: literal_repeat && pipeline.enabled? ? methods.each_with_index.filter_map { |m, i| m[:name] if repeat_paths[i].eligible? } : [],
          tracing: 'generic after tracing has ever been enabled; unknown ELF adapter selects generic'},
        predicate_guards: {enabled: predicate_guards, cached_ids: predicate_ids, each_guard: predicate_each_guard, layout_available: predicate_layout && bridge[:available], strategy: 'rooted immutable body clones; live callable lookup and visibility; exact pinned layout'},
        array_predicate: {enabled: array_predicate && pipeline.enabled?, paths: array_predicate && pipeline.enabled? ? methods.each_with_index.filter_map { |m, i| m[:name] if predicate_paths[i].eligible? } : [],
          continuation: 'live lexical constant per item; dynamic predicate does not restart reject/detect; select stays in VM'},
        semantic_pipeline: {specialization_enabled: pipeline.enabled?,
          continuations: continuations.map(&:report),
          integer_paths: methods.each_with_index.filter_map { |m, i| m[:name] if pipeline.enabled? && fast_paths[i].eligible? },
          typed_call_paths: pipeline.enabled? ? typed_paths.filter_map(&:report) : []},
        lookup: bridge, llvm: command('opt', '--version').lines.first.strip}) + "\n")
      puts "Built #{out}/tumbler_class.so"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  Tumbler::ClassBuild.new.compile(ARGV.fetch(0), ARGV.fetch(1), optimize: ENV['TUMBLER_SAFE_INTERPOLATION'] == '1',
    owner: ENV['TUMBLER_CLASS_OWNER'], selected: ENV['TUMBLER_CLASS_METHODS']&.split(','), direct_calls: ENV['TUMBLER_DIRECT_CALLS'] != '0',
    lexical_constants: ENV['TUMBLER_LEXICAL_CONSTANTS'] == '1', frame_roots: ENV['TUMBLER_FRAME_ROOTS'] == '1',
    direct_shadow: ENV['TUMBLER_DIRECT_SHADOW'] == '1', ordinary_calls: ENV['TUMBLER_ORDINARY_CALLS'] == '1',
    string_append: ENV['TUMBLER_STRING_APPEND'] == '1',
    string_append_control: ENV['TUMBLER_STRING_APPEND_CONTROL'] == '1',
    aliases: ENV.fetch('TUMBLER_CLASS_ALIASES', '').split(',').to_h { |pair| pair.split(':', 2) },
    tag_sink: ENV['TUMBLER_TAG_SINK'] == '1' || ENV['TUMBLER_TAG_SINK_CONTROL'] == '1',
    tag_sink_fusion: ENV['TUMBLER_TAG_SINK'] == '1', literal_repeat: ENV['TUMBLER_LITERAL_REPEAT'] == '1',
    array_predicate: ENV['TUMBLER_ARRAY_PREDICATE'] == '1', binding_cache: ENV['TUMBLER_BINDING_CACHE'] == '1',
    predicate_guards: ENV['TUMBLER_PREDICATE_GUARDS'] == '1', predicate_ids: ENV['TUMBLER_PREDICATE_IDS'] == '1', predicate_each_guard: ENV['TUMBLER_PREDICATE_EACH_GUARD'] != '0')
end
