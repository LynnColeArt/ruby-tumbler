# frozen_string_literal: true

require "prism"
require "json"
require "fileutils"
require "rbconfig"
require "open3"
require "digest"
require_relative "integer_fast_path"
require_relative "string_concat"
require_relative "deferred_strings"
require_relative "scalar_strings"
require_relative "call_fusion"
require_relative "byte_views"
require_relative "typed_calls"
require_relative "continuation"
require_relative "semantic_pipeline"

module Tumbler
  class Unsupported < StandardError; end

  # A structured, Ruby-aware IR. Sends remain sends, not assumed integer operations.
  class Frontend
    OPERATORS = %i[+ - * < <= > >= ==].freeze
    attr_reader :literals

    def initialize(path)
      @path = path
      @literals = []
    end

    def literal(bytes, encoding, mutable, line)
      data = { bytes: bytes, encoding: encoding }
      index = @literals.index(data) || @literals.length
      @literals << data if index == @literals.length
      { op: "string", literal: index, mutable: mutable, line: line }
    end

    def reject(node, message)
      raise Unsupported, "#{@path}:#{node.location.start_line}: #{message} (#{node.type})"
    end

    def string_encoding(node)
      if node.forced_utf8_encoding? then "UTF-8"
      elsif node.forced_binary_encoding? then "ASCII-8BIT"
      else @encoding.name end
    end

    def expression(node)
      return { op: "nil" } unless node

      location = { line: node.location.start_line }
      value = case node
      when Prism::IntegerNode
        # Heap Integer literal identity needs a constant pool, not a fresh LL2NUM per call.
        reject(node, "heap Integer literals need a constant pool; only Fixnum literals are supported") unless (-2**62...2**62).cover?(node.value)
        { op: "integer", value: node.value }
      when Prism::StringNode
        unless node.frozen? || node.mutable?
          reject(node, "chilled literals are not supported; specify frozen_string_literal: true or false")
        end
        literal(node.unescaped.bytes, string_encoding(node), node.mutable?, node.location.start_line)
      when Prism::InterpolatedStringNode
        reject(node, "frozen interpolated strings are not supported") if node.frozen?
        parts = node.parts.map do |part|
          if part.is_a?(Prism::EmbeddedStatementsNode)
            { op: "stringify", value: expression(part.statements), line: part.location.start_line }
          else
            expression(part)
          end
        end
        # A lone dynamic piece gets a source-encoded empty literal in CRuby.
        # Multiple pieces start with the first piece's encoding instead.
        if parts.length == 1 && parts.first[:op] == "stringify"
          parts.unshift(literal([], @encoding.name, false, node.location.start_line))
        end
        reject(node, "interpolation is limited to 64 pieces") if parts.length > 64
        { op: "interpolate", parts: parts }
      when Prism::NilNode
        { op: "nil" }
      when Prism::TrueNode, Prism::FalseNode
        { op: "boolean", value: node.is_a?(Prism::TrueNode) }
      when Prism::LocalVariableReadNode
        reject(node, "outer lexical locals are not supported") unless node.depth.zero?
        { op: "read", name: node.name.to_s }
      when Prism::SelfNode
        { op: 'self' }
      when Prism::ArrayNode
        reject(node, 'array literals are limited to 16 elements') if node.elements.length > 16
        { op: 'array', values: node.elements.map { |element| expression(element) } }
      when Prism::HashNode
        reject(node, 'hash literals are limited to 16 pairs') if node.elements.length > 16
        pairs = node.elements.map do |element|
          reject(element, 'hash splats are not supported') unless element.is_a?(Prism::AssocNode)
          [expression(element.key), expression(element.value)]
        end
        { op: 'hash', pairs: pairs }
      when Prism::LocalVariableWriteNode
        reject(node, "outer lexical locals are not supported") unless node.depth.zero?
        { op: "write", name: node.name.to_s, value: expression(node.value) }
      when Prism::StatementsNode
        { op: "sequence", body: node.body.map { |child| expression(child) } }
      when Prism::ParenthesesNode
        expression(node.body)
      when Prism::CallNode
        arguments = node.arguments&.arguments || []
        reject(node, 'blocks and safe navigation are not supported') if node.block || node.safe_navigation?
        if (!node.receiver || node.receiver.is_a?(Prism::SelfNode)) && /\A[a-z_]\w*\z/.match?(node.name.to_s)
          reject(node, 'bare zero-argument calls require parentheses in this experiment') if node.variable_call?
          reject(node, 'frame-dependent calls are not supported') if %i[binding eval __method__ __callee__ caller caller_locations local_variables require_relative].include?(node.name)
          reject(node, 'calls are limited to 16 arguments') if arguments.length > 16
          { op: 'call', name: node.name.to_s, arguments: arguments.map { |argument| expression(argument) } }
        elsif node.receiver && ((node.name == :byteslice && arguments.length == 2) || (node.name == :getbyte && arguments.length == 1))
          { op: node.name.to_s, receiver: expression(node.receiver), arguments: arguments.map { |argument| expression(argument) } }
        elsif node.name == :bytesize && arguments.empty? && node.receiver
          { op: "bytesize", receiver: expression(node.receiver) }
        elsif node.name == :to_s && arguments.empty? && node.receiver
          { op: 'to_s', receiver: expression(node.receiver) }
        elsif OPERATORS.include?(node.name) && arguments.length == 1
          { op: "send", operator: node.name.to_s,
            receiver: expression(node.receiver), argument: expression(arguments.first) }
        else
          reject(node, 'only same-receiver calls, binary operators, and zero-argument bytesize/to_s sends are supported')
        end
      when Prism::IfNode
        { op: "if", condition: expression(node.predicate),
          then: expression(node.statements), else: expression(node.subsequent) }
      when Prism::UnlessNode
        # Ruby tests truthiness directly: sending ! would invoke an overridable
        # method. Reuse the existing branch IR, evaluating the predicate once.
        { op: "if", condition: expression(node.predicate),
          then: expression(node.else_clause), else: expression(node.statements) }
      when Prism::ElseNode
        expression(node.statements)
      when Prism::WhileNode
        reject(node, "post-test while is not supported") if node.begin_modifier?
        { op: "while", condition: expression(node.predicate), body: expression(node.statements) }
      else
        reject(node, "unsupported syntax")
      end
      value.merge(location)
    end

    def compile
      parsed = Prism.parse_file(@path)
      @encoding = parsed.source.encoding
      unless parsed.success?
        raise Unsupported, parsed.errors.map { |error| "#{@path}:#{error.location.start_line}: #{error.message}" }.join("\n")
      end
      definitions = parsed.value.statements&.body || []
      raise Unsupported, "#{@path}: expected at least one method definition" if definitions.empty?
      names = []
      definitions.map do |node|
        reject(node, "only plain method definitions at top level are supported") unless node.is_a?(Prism::DefNode)
        reject(node, "singleton methods are not supported") if node.receiver
        reject(node, "method name must be a simple identifier") unless /\A[a-z_]\w*\z/.match?(node.name.to_s)
        reject(node, "duplicate method definition") if names.include?(node.name)
        names << node.name
        parameters = node.parameters
        if parameters && (!parameters.optionals.empty? || parameters.rest || !parameters.posts.empty? ||
                          !parameters.keywords.empty? || parameters.keyword_rest || parameters.block ||
                          parameters.requireds.any? { |param| !param.is_a?(Prism::RequiredParameterNode) })
          reject(node, "only required positional parameters are supported")
        end
        { name: node.name.to_s, parameters: (parameters&.requireds || []).map { |param| param.name.to_s },
          locals: node.locals.map(&:to_s), body: expression(node.body), line: node.location.start_line }
      end
    end
  end

  # Every Ruby VALUE lives in a registered root slot before a subsequent allocating call.
  # LLVM can optimize loads and branches, but runtime sends retain dynamic dispatch.
  class LLVM
    attr_reader :slot_count

    def initialize(method, index, call_ids = {})
      @method, @index = method, index
      @call_ids = call_ids
      @slots = method[:locals].each_with_index.to_h
      @slot_count = @slots.length
      if self_used?(method[:body])
        @self_slot = @slot_count
        @slot_count += 1
      end
      @free_slots = []
      @serial = 0
      @lines = []
      @constants = []
    end

    def self_used?(value)
      case value
      when Hash then %w[self call].include?(value[:op]) || value.values.any? { |child| self_used?(child) }
      when Array then value.any? { |child| self_used?(child) }
      else false
      end
    end

    def temp
      @serial += 1
      "%v#{@serial}"
    end

    def label
      @serial += 1
      "block#{@serial}"
    end

    def emit(line)
      @lines << "  #{line}"
    end

    def block(name)
      @lines << "#{name}:"
    end

    def allocate
      return @free_slots.pop unless @free_slots.empty?
      slot = @slot_count
      @slot_count += 1
      slot
    end

    def release(slot)
      raise Unsupported, "attempt to release a local root" if slot < @slots.length
      raise Unsupported, "root released twice" if @free_slots.include?(slot)
      nil_value = temp
      emit "#{nil_value} = call i64 @tumbler_nil()"
      store(slot, nil_value)
      @free_slots << slot
    end

    def load(slot)
      pointer, value = temp, temp
      emit "#{pointer} = getelementptr i64, ptr %slots, i64 #{slot}"
      emit "#{value} = load i64, ptr #{pointer}, align 8"
      value
    end

    def store(slot, value)
      pointer = temp
      emit "#{pointer} = getelementptr i64, ptr %slots, i64 #{slot}"
      emit "store i64 #{value}, ptr #{pointer}, align 8"
      slot
    end

    def helper(name, arguments)
      value = temp
      emit "#{value} = call i64 @#{name}(#{arguments})"
      store(allocate, value)
    end

    def condition(node)
      slot = expression(node)
      value, truth = load(slot), temp
      emit "#{truth} = call i32 @tumbler_truthy(i64 #{value})"
      bit = temp
      emit "#{bit} = icmp ne i32 #{truth}, 0"
      release(slot)
      bit
    end

    def expression(node)
      case node[:op]
      when "integer"
        helper("tumbler_integer", "i64 #{node[:value]}")
      when "string"
        helper("tumbler_literal", "i32 #{node[:literal]}, i32 #{node[:mutable] ? 1 : 0}")
      when "stringify"
        value = expression(node[:value])
        result = helper("tumbler_stringify", "i64 #{load(value)}")
        release(value)
        result
      when "interpolate"
        # Keep every piece rooted until ALL conversions have run. Later conversions
        # can mutate a String returned by an earlier one before concatenation.
        pieces = node[:parts].map { |part| expression(part) }
        name = "@pieces_#{@index}_#{@constants.length}"
        @constants << "#{name} = private constant [#{pieces.length} x i32] [#{pieces.map { |slot| "i32 #{slot}" }.join(', ')}]"
        result = helper("tumbler_interpolate", "ptr %slots, i32 #{pieces.length}, ptr #{name}")
        pieces.each { |piece| release(piece) }
        result
      when "nil"
        helper("tumbler_nil", "")
      when "boolean"
        helper("tumbler_boolean", "i32 #{node[:value] ? 1 : 0}")
      when "read"
        # Copy: RHS evaluation may mutate the local after its receiver was evaluated.
        store(allocate, load(@slots.fetch(node[:name])))
      when 'self'
        store(allocate, load(@self_slot))
      when 'call', 'array', 'hash'
        children = node[:op] == 'call' ? node[:arguments] : node[:op] == 'hash' ? node[:pairs].flatten(1) : node[:values]
        arguments = children.map { |argument| expression(argument) }
        name = "@arguments_#{@index}_#{@constants.length}"
        @constants << "#{name} = private constant [#{[arguments.length, 1].max} x i32] [#{(arguments.empty? ? [0] : arguments).map { |slot| "i32 #{slot}" }.join(', ')}]"
        call = node[:op] == 'call' ? "i64 #{load(@self_slot)}, i32 #{@call_ids.fetch(node[:name])}, " : ''
        result = helper(node[:op] == 'call' ? 'tumbler_call' : node[:op] == 'hash' ? 'tumbler_hash' : 'tumbler_array',
                        "#{call}ptr %slots, i32 #{arguments.length}, ptr #{name}")
        arguments.each { |argument| release(argument) }
        result
      when 'to_s'
        receiver = expression(node[:receiver])
        result = helper('tumbler_to_s', "i64 #{load(receiver)}")
        release(receiver)
        result
      when "write"
        value = expression(node[:value])
        store(@slots.fetch(node[:name]), load(value))
        value
      when "sequence"
        return expression({ op: "nil" }) if node[:body].empty?
        result = nil
        node[:body].each do |child|
          release(result) if result
          result = expression(child)
        end
        result
      when "send"
        receiver = expression(node[:receiver])
        argument = expression(node[:argument])
        operator = Frontend::OPERATORS.index(node[:operator].to_sym)
        result = helper("tumbler_send", "i64 #{load(receiver)}, i64 #{load(argument)}, i32 #{operator}")
        release(receiver)
        release(argument)
        result
      when 'byteslice', 'getbyte'
        receiver = expression(node[:receiver])
        arguments = node[:arguments].map { |argument| expression(argument) }
        result = helper("tumbler_#{node[:op]}", "i64 #{load(receiver)}, #{arguments.map { |argument| "i64 #{load(argument)}" }.join(', ')}")
        ([receiver] + arguments).each { |argument| release(argument) }
        result
      when "bytesize"
        receiver = expression(node[:receiver])
        result = helper("tumbler_bytesize", "i64 #{load(receiver)}")
        release(receiver)
        result
      when "if"
        result = allocate
        truth = condition(node[:condition])
        yes, no, done = label, label, label
        emit "br i1 #{truth}, label %#{yes}, label %#{no}"
        block(yes)
        branch_result = expression(node[:then])
        store(result, load(branch_result))
        release(branch_result)
        emit "br label %#{done}"
        block(no)
        branch_result = expression(node[:else])
        store(result, load(branch_result))
        release(branch_result)
        emit "br label %#{done}"
        block(done)
        result
      when "while"
        check, body, done = label, label, label
        emit "br label %#{check}"
        block(check)
        # An interrupt may run Ruby and redefine operators; sends recheck after it.
        emit "call void @tumbler_safepoint()"
        truth = condition(node[:condition])
        emit "br i1 #{truth}, label %#{body}, label %#{done}"
        block(body)
        release(expression(node[:body]))
        emit "br label %#{check}"
        block(done)
        expression({ op: "nil" })
      else
        raise Unsupported, "invalid IR operation: #{node[:op]}"
      end
    end

    def compile
      block("entry")
      store(@self_slot, '%self') if @self_slot
      result = expression(@method[:body])
      emit "ret i64 #{load(result)}"
      @constants.join("\n") + "\ndefine hidden i64 @tumbler_body_#{@index}(ptr %slots, i64 %self) {\n#{@lines.join("\n")}\n}\n"
    end
  end

  class Build
    DECLARATIONS = <<~LLVM
      declare i64 @tumbler_integer(i64)
      declare i64 @tumbler_literal(i32, i32)
      declare i64 @tumbler_stringify(i64)
      declare i64 @tumbler_interpolate(ptr, i32, ptr)
      declare i64 @tumbler_nil()
      declare i64 @tumbler_boolean(i32)
      declare i32 @tumbler_truthy(i64)
      declare i64 @tumbler_send(i64, i64, i32)
      declare i64 @tumbler_bytesize(i64)
      declare i64 @tumbler_byteslice(i64, i64, i64)
      declare i64 @tumbler_getbyte(i64, i64)
      declare i64 @tumbler_call(i64, i32, ptr, i32, ptr)
      declare i64 @tumbler_array(ptr, i32, ptr)
      declare i64 @tumbler_hash(ptr, i32, ptr)
      declare i64 @tumbler_to_s(i64)
      declare void @tumbler_safepoint()
      declare i64 @tumbler_immediate(i64, i32)
      declare {i64, i1} @llvm.sadd.with.overflow.i64(i64, i64)
      declare {i64, i1} @llvm.ssub.with.overflow.i64(i64, i64)
      declare {i64, i1} @llvm.smul.with.overflow.i64(i64, i64)
    LLVM

    def command(*args)
      output, status = Open3.capture2e(*args)
      raise Unsupported, "command failed: #{args.join(' ')}\n#{output}" unless status.success?
      output
    end

    def native_lookup_bridge(enabled)
      return { available: false, reason: 'no fused methods' } unless enabled
      library = File.realpath(File.join(RbConfig::CONFIG.fetch('libdir'), RbConfig::CONFIG.fetch('LIBRUBY_SO')))
      symbols = command('nm', library)
      offsets = %w[rb_method_entry rb_method_boundp].to_h do |name|
        match = /^([0-9a-f]+) [Tt] #{name}$/.match(symbols)
        raise Unsupported, "runtime has no #{name} symbol" unless match
        [name, match[1].to_i(16)]
      end
      id = /Build ID: ([0-9a-f]+)/.match(command('readelf', '-n', library))&.[](1)
      raise Unsupported, 'runtime has no ELF build ID' unless id && id.length == 40
      expected = ENV.fetch('TUMBLER_LOOKUP_BUILD_ID_FOR_TEST', id)
      raise Unsupported, 'lookup build ID must be 40 hexadecimal digits' unless /\A[0-9a-f]{40}\z/.match?(expected)
      { available: true, library_sha256: Digest::SHA256.file(library).hexdigest,
        build_id: id, expected_build_id: expected, offsets: offsets }
    rescue Unsupported, Errno::ENOENT => error
      { available: false, reason: error.message }
    end

    def call_names(value)
      case value
      when Hash
        (value[:op] == 'call' ? [value[:name]] : []) + value.values.flat_map { |child| call_names(child) }
      when Array then value.flat_map { |child| call_names(child) }
      else []
      end
    end

    def compile(source, output_dir)
      unless RUBY_ENGINE == "ruby" && RUBY_VERSION == "4.0.7" && [0].pack("J").bytesize == 8
        raise Unsupported, "native experiment requires 64-bit CRuby 4.0.7"
      end
      frontend = Frontend.new(source)
      pipeline = SemanticPipeline.new(frontend.compile, backend: :kernel)
      methods = pipeline.lower
      out = File.expand_path(output_dir)
      FileUtils.mkdir_p(out)
      names = (methods.map { |method| method[:name] } + call_names(methods)).uniq
      call_ids = names.each_with_index.to_h
      generators = methods.each_with_index.map { |method, index| LLVM.new(method, index, call_ids) }
      fast_paths = pipeline.integer_paths
      string_paths = methods.map { |method| StringConcat.new(method) }
      deferred_paths = methods.map { |method| DeferredStrings.new(method) }
      scalar_paths = methods.each_with_index.map do |method, index|
        ScalarStrings.new(method, index) unless deferred_paths[index].eligible?
      end
      view_paths = methods.each_with_index.map { |method, index| ByteViews.new(method, index) }
      fused_paths = methods.each_with_index.map { |method, index| CallFusion.new(method, index, methods) }
      typed_paths = pipeline.typed_paths
      File.write(File.join(out, 'semantic-ir.json'), JSON.pretty_generate(pipeline.report.merge(literals: frontend.literals), max_nesting: false) + "\n")
      bridge = native_lookup_bridge(fused_paths.any?(&:eligible?) || (pipeline.enabled? && typed_paths.any?(&:eligible?)))
      primitive_ir = pipeline.enabled? ? fast_paths.map(&:compile).join("\n") + typed_paths.map(&:compile).join("\n") : ''
      llvm = DECLARATIONS + generators.map(&:compile).join("\n") + primitive_ir
      File.write(File.join(out, "methods.ll"), llvm)
      File.write(File.join(out, "ruby-ir.json"), JSON.pretty_generate({ schema_version: 1,
        literals: frontend.literals, methods: methods,
        deferred_strings: deferred_paths.filter_map(&:report),
        scalar_strings: scalar_paths.compact.filter_map(&:report),
        call_fusion: fused_paths.filter_map(&:report), byte_views: view_paths.filter_map(&:report), typed_calls: typed_paths.filter_map(&:report) }, max_nesting: false) + "\n")
      wrappers = methods.each_with_index.map do |method, index|
        param_slots = method[:parameters].map { |name| method[:locals].index(name) }
        fast_entry = if pipeline.enabled? && fast_paths[index].eligible?
          <<~C
            if (tumbler_fast_eligible(argc, argv, #{fast_paths[index].mask})) {
              long arguments[#{[param_slots.length, 1].max}];
              for (int i = 0; i < argc; ++i) arguments[i] = FIX2LONG(argv[i]);
              VALUE result;
              if (tumbler_fast_body_#{index}(arguments, &result)) return result;
            }
          C
        else
          ""
        end
        <<~C
          #{pipeline.enabled? ? typed_paths[index].declaration : ''}
          #{view_paths[index].definition}
          #{scalar_paths[index]&.definition}
          #{fused_paths[index].definition}
          extern VALUE tumbler_body_#{index}(VALUE *slots, VALUE self);
          #{pipeline.enabled? && fast_paths[index].eligible? ? "extern int tumbler_fast_body_#{index}(long *arguments, VALUE *result);" : ''}
          static VALUE entry_#{index}(int argc, VALUE *argv, VALUE self) {
            rb_check_arity(argc, #{method[:parameters].length}, #{method[:parameters].length});
            #{pipeline.enabled? ? typed_paths[index].entry : ''}
            #{view_paths[index].entry}
            #{fused_paths[index].entry}
            #{string_paths[index].entry}
            #{fast_entry}
            #{deferred_paths[index].entry}
            #{scalar_paths[index]&.entry}
            VALUE slots[#{[generators[index].slot_count, 1].max}];
            static const size_t param_slots[] = {#{param_slots.empty? ? '0' : param_slots.join(', ')}};
            struct tumbler_frame frame = {slots, #{generators[index].slot_count}, 0,
              argv, argc, param_slots, tumbler_body_#{index}, self};
            for (size_t i = 0; i < frame.count; ++i) slots[i] = Qnil;
            return rb_ensure(tumbler_execute, (VALUE)&frame, tumbler_cleanup, (VALUE)&frame);
          }
        C
      end.join("\n")
      definitions = methods.each_with_index.map do |method, index|
        "rb_define_singleton_method(mod, #{method[:name].to_json}, entry_#{index}, -1);\ntumbler_capture_method(mod, #{index});"
      end.join("\n")
      pool_initializers = frontend.literals.each_with_index.map do |literal, index|
        # Fixed-width octal escapes preserve arbitrary source bytes without C escapes.
        bytes = literal[:bytes].map { |byte| "\\%03o" % byte }.join
        <<~C
          literal_values[#{index}] = rb_str_to_interned_str(rb_enc_str_new("#{bytes}", #{literal[:bytes].length}, rb_enc_find(#{literal[:encoding].to_json})));
          literal_metadata[#{index}].length = RSTRING_LEN(literal_values[#{index}]);
          literal_metadata[#{index}].encoding = rb_enc_get(literal_values[#{index}]);
          literal_metadata[#{index}].dummy = rb_enc_dummy_p(literal_metadata[#{index}].encoding);
          literal_metadata[#{index}].range = rb_enc_str_coderange(literal_values[#{index}]);
        C
      end.join("\n")
      runtime = File.read(File.expand_path("../runtime/native.c", __dir__))
      runtime += File.read(File.expand_path('../runtime/method_lookup.c', __dir__))
      runtime += File.read(File.expand_path('../runtime/byte_views.c', __dir__))
      build_id = bridge.fetch(:expected_build_id, '00' * 20).scan(/../).map { |byte| "0x#{byte}" }.join(', ')
      runtime = <<~C + runtime
        #ifndef _GNU_SOURCE
        #define _GNU_SOURCE
        #endif
        #include <ruby.h>
        #define TUMBLER_LITERAL_COUNT #{[frontend.literals.length, 1].max}
        #define TUMBLER_METHOD_COUNT #{methods.length}
        #define TUMBLER_CALL_COUNT #{[names.length, 1].max}
        #define TUMBLER_VIEW_MATERIALIZE #{ENV['TUMBLER_MATERIALIZE_BYTE_VIEWS'] == '1' ? 1 : 0}
        #define TUMBLER_VIEW_VECTORIZE #{ENV['TUMBLER_DISABLE_VIEW_VECTORIZE'] == '1' ? 0 : 1}
        #define TUMBLER_LOOKUP_ENABLED #{bridge[:available] ? 1 : 0}
        #define TUMBLER_LOOKUP_OFFSET #{bridge.dig(:offsets, 'rb_method_entry') || 0}UL
        #define TUMBLER_LOOKUP_ANCHOR #{bridge.dig(:offsets, 'rb_method_boundp') || 0}UL
        static const unsigned char tumbler_expected_build_id[] = {#{build_id}};
        static VALUE literal_values[TUMBLER_LITERAL_COUNT];
      C
      File.write(File.join(out, "runtime.c"), runtime + wrappers + <<~C)
        RUBY_FUNC_EXPORTED void Init_tumbler_native(void) {
          tumbler_init_operators();
          for (size_t i = 0; i < #{frontend.literals.length}; ++i) {
            literal_values[i] = Qnil;
            rb_gc_register_address(&literal_values[i]);
          }
          #{pool_initializers}
          VALUE mod = rb_define_module("TumblerNative");
          #{names.each_with_index.map { |name, index| "tumbler_method_ids[#{index}] = rb_intern(#{name.to_json});" }.join("\n")}
          tumbler_init_lookup(mod);
          #{definitions}
        }
      C
      headers = %w[rubyhdrdir rubyarchhdrdir].flat_map { |key| ["-I", RbConfig::CONFIG.fetch(key)] }
      command("clang", "-O1", "-fPIC", "-fvisibility=hidden", "-emit-llvm", "-c", *headers,
              File.join(out, "runtime.c"), "-o", File.join(out, "runtime.bc"))
      command("llvm-link", File.join(out, "runtime.bc"), File.join(out, "methods.ll"), "-o", File.join(out, "linked.bc"))
      command("opt", "-passes=default<O3>", "-S", File.join(out, "linked.bc"), "-o", File.join(out, "optimized.ll"))
      command("clang", "-O3", "-fPIC", "-fuse-ld=lld", "-shared", File.join(out, "optimized.ll"), "-o", File.join(out, "tumbler_native.so"))
      File.write(File.join(out, "manifest.json"), JSON.pretty_generate({
        schema_version: 1, ruby: RUBY_DESCRIPTION, prism: Prism::VERSION,
        clang: command("clang", "--version").lines.first.strip,
        llvm: command("opt", "--version").lines.map(&:strip).find { |line| line.include?("LLVM version") },
        source: File.expand_path(source), source_sha256: Digest::SHA256.file(source).hexdigest,
        build_image: ENV["TUMBLER_BUILD_IMAGE"],
        methods: methods.map { |method| method[:name] },
        integer_fast_paths: methods.each_with_index.filter_map { |method, index| method[:name] if pipeline.enabled? && fast_paths[index].eligible? },
        string_concat_paths: methods.each_with_index.filter_map do |method, index|
          { name: method[:name], parts: string_paths[index].parts.length, kind: string_paths[index].kind } if string_paths[index].eligible?
        end,
        string_literals: frontend.literals.length,
        literal_metadata_cache: ENV['TUMBLER_DISABLE_LITERAL_CACHE'] != '1',
        native_lookup_bridge: bridge,
        byte_view_paths: view_paths.filter_map(&:report),
        typed_call_paths: pipeline.enabled? ? typed_paths.filter_map(&:report) : [],
        call_fusion_paths: fused_paths.filter_map do |path|
          report = path.report
          { name: report[:name], result_type: report[:result_type], calls: report[:calls].length,
            method_dependencies: report[:method_dependencies], virtual_constructions: report[:constructions].length,
            distinct_construction_checks: report[:distinct_construction_checks],
            original_queries: report[:original_queries], distinct_lengths: report[:distinct_lengths],
            uses_decimal: report[:uses_decimal] } if report
        end,
        scalar_string_paths: scalar_paths.compact.filter_map do |path|
          report = path.report
          { name: report[:name], queries: report[:queries].length,
            virtual_constructions: report[:constructions].length,
            integer_arguments: report[:integer_arguments], integer_mask: report[:integer_mask],
            result_type: report[:result_type] } if report
        end,
        deferred_string_paths: methods.each_with_index.filter_map do |method, index|
          report = deferred_paths[index].report
          { name: method[:name], parts: deferred_paths[index].parts.length,
            consumer: report[:consumer],
            virtual_constructions: report[:constructions].length,
            checked_atoms: report[:atoms].length } if report
        end,
        conservative_root_slots: methods.each_with_index.to_h { |method, index| [method[:name], generators[index].slot_count] },
        fast_path_loop_budget: IntegerFastPath::LOOP_BUDGET,
        limitation: "Separate native entry points; no transparent method replacement or tracing/refinement support"
      }) + "\n")
      puts "Built #{out}/tumbler_native.so"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.length != 2
    warn "Usage: ruby compiler/tumbler.rb SOURCE.rb OUTPUT_DIRECTORY"
    exit 2
  end
  begin
    Tumbler::Build.new.compile(*ARGV)
  rescue Tumbler::Unsupported, SystemCallError => error
    warn "tumbler: #{error.message}"
    exit 2
  end
end
