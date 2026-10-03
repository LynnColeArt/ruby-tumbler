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
        encoding = if node.forced_utf8_encoding? then "UTF-8"
                   elsif node.forced_binary_encoding? then "ASCII-8BIT"
                   else @encoding.name end
        literal(node.unescaped.bytes, encoding, node.mutable?, node.location.start_line)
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
      when Prism::LocalVariableWriteNode
        reject(node, "outer lexical locals are not supported") unless node.depth.zero?
        { op: "write", name: node.name.to_s, value: expression(node.value) }
      when Prism::StatementsNode
        { op: "sequence", body: node.body.map { |child| expression(child) } }
      when Prism::ParenthesesNode
        expression(node.body)
      when Prism::CallNode
        arguments = node.arguments&.arguments || []
        unless node.receiver && !node.block && !node.safe_navigation?
          reject(node, "only explicit binary operators and zero-argument bytesize sends are supported")
        end
        if node.name == :bytesize && arguments.empty?
          { op: "bytesize", receiver: expression(node.receiver) }
        elsif OPERATORS.include?(node.name) && arguments.length == 1
          { op: "send", operator: node.name.to_s,
            receiver: expression(node.receiver), argument: expression(arguments.first) }
        else
          reject(node, "only explicit binary operators and zero-argument bytesize sends are supported")
        end
      when Prism::IfNode
        { op: "if", condition: expression(node.predicate),
          then: expression(node.statements), else: expression(node.subsequent) }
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

    def initialize(method, index)
      @method, @index = method, index
      @slots = method[:locals].each_with_index.to_h
      @slot_count = @slots.length
      @free_slots = []
      @serial = 0
      @lines = []
      @constants = []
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
      result = expression(@method[:body])
      emit "ret i64 #{load(result)}"
      @constants.join("\n") + "\ndefine hidden i64 @tumbler_body_#{@index}(ptr %slots) {\n#{@lines.join("\n")}\n}\n"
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

    def compile(source, output_dir)
      unless RUBY_ENGINE == "ruby" && RUBY_VERSION == "4.0.7" && [0].pack("J").bytesize == 8
        raise Unsupported, "native experiment requires 64-bit CRuby 4.0.7"
      end
      frontend = Frontend.new(source)
      methods = frontend.compile
      out = File.expand_path(output_dir)
      FileUtils.mkdir_p(out)
      generators = methods.each_with_index.map { |method, index| LLVM.new(method, index) }
      fast_paths = methods.each_with_index.map { |method, index| IntegerFastPath.new(method, index) }
      string_paths = methods.map { |method| StringConcat.new(method) }
      deferred_paths = methods.map { |method| DeferredStrings.new(method) }
      scalar_paths = methods.each_with_index.map do |method, index|
        ScalarStrings.new(method, index) unless deferred_paths[index].eligible?
      end
      llvm = DECLARATIONS + generators.map(&:compile).join("\n") + fast_paths.map(&:compile).join("\n")
      File.write(File.join(out, "methods.ll"), llvm)
      File.write(File.join(out, "ruby-ir.json"), JSON.pretty_generate({ schema_version: 1,
        literals: frontend.literals, methods: methods,
        deferred_strings: deferred_paths.filter_map(&:report),
        scalar_strings: scalar_paths.compact.filter_map(&:report) }) + "\n")
      wrappers = methods.each_with_index.map do |method, index|
        param_slots = method[:parameters].map { |name| method[:locals].index(name) }
        fast_entry = if fast_paths[index].eligible?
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
          #{scalar_paths[index]&.definition}
          extern VALUE tumbler_body_#{index}(VALUE *slots);
          #{fast_paths[index].eligible? ? "extern int tumbler_fast_body_#{index}(long *arguments, VALUE *result);" : ''}
          static VALUE entry_#{index}(int argc, VALUE *argv, VALUE self) {
            rb_check_arity(argc, #{method[:parameters].length}, #{method[:parameters].length});
            #{string_paths[index].entry}
            #{fast_entry}
            #{deferred_paths[index].entry}
            #{scalar_paths[index]&.entry}
            VALUE slots[#{[generators[index].slot_count, 1].max}];
            static const size_t param_slots[] = {#{param_slots.empty? ? '0' : param_slots.join(', ')}};
            struct tumbler_frame frame = {slots, #{generators[index].slot_count}, 0,
              argv, argc, param_slots, tumbler_body_#{index}};
            for (size_t i = 0; i < frame.count; ++i) slots[i] = Qnil;
            return rb_ensure(tumbler_execute, (VALUE)&frame, tumbler_cleanup, (VALUE)&frame);
          }
        C
      end.join("\n")
      definitions = methods.each_with_index.map do |method, index|
        "rb_define_singleton_method(mod, #{method[:name].to_json}, entry_#{index}, -1);"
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
      runtime = "#include <ruby.h>\n#define TUMBLER_LITERAL_COUNT #{[frontend.literals.length, 1].max}\nstatic VALUE literal_values[TUMBLER_LITERAL_COUNT];\n" + runtime
      File.write(File.join(out, "runtime.c"), runtime + wrappers + <<~C)
        RUBY_FUNC_EXPORTED void Init_tumbler_native(void) {
          tumbler_init_operators();
          for (size_t i = 0; i < #{frontend.literals.length}; ++i) {
            literal_values[i] = Qnil;
            rb_gc_register_address(&literal_values[i]);
          }
          #{pool_initializers}
          VALUE mod = rb_define_module("TumblerNative");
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
        integer_fast_paths: methods.each_with_index.filter_map { |method, index| method[:name] if fast_paths[index].eligible? },
        string_concat_paths: methods.each_with_index.filter_map do |method, index|
          { name: method[:name], parts: string_paths[index].parts.length, kind: string_paths[index].kind } if string_paths[index].eligible?
        end,
        string_literals: frontend.literals.length,
        literal_metadata_cache: ENV['TUMBLER_DISABLE_LITERAL_CACHE'] != '1',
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
