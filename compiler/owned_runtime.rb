# frozen_string_literal: true
# Experimental standalone backend. Parsing and semantic sends use the existing
# frontend; unsupported runtime operations reject the entire compilation unit.
gem 'prism', '1.8.1'
require_relative 'class_methods'

module Tumbler
  class OwnedInteger < IntegerFastPath
    def compile
      prepare_locals(shared_budget: true)
      store('%result', expression(@method[:body]))
      emit 'ret i32 1'
      block('bailout')
      emit 'ret i32 0'
      "define hidden i32 @tumbler_owned_#{@index}(ptr %arguments, ptr %result, ptr %budget) {\n#{@lines.join("\n")}\n}\n"
    end
  end

  # Assignment sends are supported only by the owned backend. The CRuby
  # frontend's existing conservative policy remains intact.
  class OwnedFrontend < ClassFrontend
    def expression(node)
      if node.is_a?(Prism::CallNode) && node.name == :[]= && node.receiver && !node.block && !node.safe_navigation?
        args = node.arguments&.arguments || []
        reject(node, 'owned indexed assignment requires two positional arguments') unless args.length == 2 && args.none? { |a| a.is_a?(Prism::KeywordHashNode) || a.is_a?(Prism::SplatNode) }
        return {op: 'ruby_send', name: '[]=', receiver: expression(node.receiver), arguments: args.map { |a| expression(a) }, keywords: [], context: false,
                dispatch: node.receiver.is_a?(Prism::SelfNode) ? 'self' : 'explicit', assignment: node.attribute_write?, line: node.location.start_line}
      end
      super
    end
  end

  class OwnedBytecode
    attr_reader :code, :slots
    def initialize(method, names)
      @names, @code = names, []
      locals = (method[:parameters] + method[:locals]).uniq
      @locals = locals.each_with_index.to_h
      @slots = locals.length
      result = expression(method[:body])
      emit('RT_RETURN', a: result)
      raise Unsupported, 'owned runtime: at most 512 value slots' if @slots > 512
    end
    def slot
      result = @slots
      @slots += 1
      result
    end
    def emit(op, **fields)
      @code << {op: op, **fields}
      @code.length - 1
    end
    def expression(node)
      dst = slot
      case node[:op]
      when 'integer' then emit('RT_INT', dst: dst, immediate: node[:value])
      when 'boolean' then emit('RT_BOOL', dst: dst, immediate: node[:value] ? 1 : 0)
      when 'nil' then emit('RT_LOAD_NIL', dst: dst)
      when 'self' then emit('RT_LOAD_SELF', dst: dst)
      when 'string' then emit('RT_LITERAL', dst: dst, id: node[:literal], immediate: node[:mutable] ? 1 : 0)
      when 'array'
        values = node[:values].map { |v| expression(v) }
        raise Unsupported, 'owned runtime: at most 16 array literal elements' if values.length > 16
        emit('RT_ARRAY_NEW', dst: dst, argc: values.length, arguments: values)
      when 'hash'
        # CRuby evaluates all pairs before constructing the Hash. A later
        # expression can mutate an earlier String key before it is copied.
        pairs = node[:pairs].map { |key, value| [expression(key), expression(value)] }
        emit('RT_HASH_NEW', dst: dst, immediate: pairs.length)
        pairs.each do |k, v|
          # Literal insertion is internal and does not call Hash#[]=.
          emit('RT_BUILTIN', dst: slot, a: dst, id: 'RT_B_SET', argc: 2, arguments: [k, v], immediate: 1)
        end
      when 'read' then emit('RT_MOVE', dst: dst, a: @locals.fetch(node[:name]))
      when 'write'
        value = expression(node[:value])
        emit('RT_MOVE', dst: @locals.fetch(node[:name]), a: value)
        emit('RT_MOVE', dst: dst, a: value)
      when 'sequence'
        value = node[:body].map { |child| expression(child) }.last
        value ? emit('RT_MOVE', dst: dst, a: value) : emit('RT_LOAD_NIL', dst: dst)
      when 'if'
        condition = expression(node[:condition])
        branch = emit('RT_BRANCH', a: condition)
        yes = expression(node[:then])
        emit('RT_MOVE', dst: dst, a: yes)
        jump = emit('RT_JUMP')
        @code[branch][:id] = @code.length
        no = expression(node[:else])
        emit('RT_MOVE', dst: dst, a: no)
        @code[jump][:id] = @code.length
      when 'logical'
        left = expression(node[:left])
        emit('RT_MOVE', dst: dst, a: left)
        branch = emit('RT_BRANCH', a: left)
        jump = emit('RT_JUMP') if node[:kind] == 'or'
        @code[branch][:id] = @code.length if jump
        right = expression(node[:right])
        emit('RT_MOVE', dst: dst, a: right)
        @code[jump || branch][:id] = @code.length
      when 'while'
        check = @code.length
        condition = expression(node[:condition])
        branch = emit('RT_BRANCH', a: condition)
        expression(node[:body])
        emit('RT_JUMP', id: check)
        @code[branch][:id] = @code.length
        emit('RT_LOAD_NIL', dst: dst)
      when 'ruby_send'
        raise Unsupported, 'owned runtime: keyword/context send' unless node[:keywords].empty? && !node[:context]
        receiver = expression(node[:receiver])
        arguments = node[:arguments].map { |child| expression(child) }
        raise Unsupported, 'owned runtime: at most 16 arguments' if arguments.length > 16
        if %w[implicit self].include?(node[:dispatch]) && @names.include?(node[:name])
          emit('RT_CALL', dst: dst, id: @names.index(node[:name]), argc: arguments.length, arguments: arguments)
        elsif node[:dispatch] == 'explicit' && Frontend::OPERATORS.include?(node[:name].to_sym) && arguments.length == 1
          emit('RT_OPERATOR', dst: dst, a: receiver, b: arguments[0], id: Frontend::OPERATORS.index(node[:name].to_sym))
        elsif node[:dispatch] == 'explicit' && node[:name] == 'bytesize' && arguments.empty?
          emit('RT_BYTESIZE', dst: dst, a: receiver)
        elsif node[:dispatch] == 'explicit' && (builtin = {'[]'=>'GET', '[]='=>'SET', '<<'=>'PUSH', 'size'=>'SIZE', 'length'=>'LENGTH', 'keys'=>'KEYS', 'clear'=>'CLEAR', 'equal?'=>'IDENTITY', 'freeze'=>'FREEZE', 'frozen?'=>'FROZEN', 'to_s'=>'TO_S'}[node[:name]])
          emit('RT_BUILTIN', dst: dst, a: receiver, id: "RT_B_#{builtin}", argc: arguments.length, arguments: arguments)
        elsif node[:dispatch] == 'explicit' && node[:name] == 'call'
          emit('RT_CALLBACK_CALL', dst: dst, a: receiver, argc: arguments.length, arguments: arguments)
        else
          raise Unsupported, "owned runtime: unsupported send #{node[:name]} at line #{node[:line]}"
        end
        emit('RT_MOVE', dst: dst, a: arguments.last) if node[:assignment]
      else
        raise Unsupported, "owned runtime: unsupported #{node[:op]} at line #{node[:line]}"
      end
      dst
    end
    def c
      @code.map do |instruction|
        '{' + instruction.map { |key, value| ".#{key}=#{value.is_a?(Array) ? '{' + value.join(',') + '}' : value}" }.join(',') + '}'
      end.join(",\n")
    end
  end

  # A bounded, pure String graph, accepting only reads/frozen literals/+ and
  # same-receiver calls. No allocation identity escapes before the root result.
  class OwnedStrings
    class Ineligible < StandardError; end
    attr_reader :dependencies, :mask, :parts, :length_only, :constructed
    def initialize(method, methods, bindings: nil)
      @methods = methods.to_h { |definition| [definition[:name], definition] }
      @dependencies, @mask, @nodes = [], 0, 0
      bindings ||= method[:parameters].each_with_index.to_h { |name, i| [name, ["arguments[#{i}]", false]] }
      @parts, @constructed, @length_only = visit(method[:body], bindings, [method[:name]])
      @dependencies |= [method[:name]]
      @eligible = true
    rescue Ineligible
      @eligible = false
    end
    def eligible? = @eligible
    def visit(node, bindings, active)
      @nodes += 1
      raise Ineligible if @nodes > 512 || active.length > 8
      case node[:op]
      when 'sequence'
        raise Ineligible unless node[:body].length == 1
        visit(node[:body][0], bindings, active)
      when 'read'
        value, constructed = bindings.fetch(node[:name]) { raise Ineligible }
        [Array(value), constructed, false]
      when 'string'
        raise Ineligible if node[:mutable]
        [["state->literals[#{node[:literal]}]"], false, false]
      when 'ruby_send'
        raise Ineligible unless node[:keywords].empty? && !node[:context]
        if node[:dispatch] == 'explicit' && node[:name] == '+' && node[:arguments].length == 1
          left, _, size = visit(node[:receiver], bindings, active)
          right, _, other_size = visit(node[:arguments][0], bindings, active)
          raise Ineligible if size || other_size || left.length + right.length > 64
          @mask |= 1 << 8
          [left + right, true, false]
        elsif node[:dispatch] == 'explicit' && node[:name] == 'bytesize' && node[:arguments].empty?
          pieces, made, size = visit(node[:receiver], bindings, active)
          raise Ineligible if size
          @mask |= 1 << 9
          [pieces, made, true]
        elsif %w[implicit self].include?(node[:dispatch])
          name = node[:name]
          raise Ineligible if active.include?(name)
          callee = @methods.fetch(name) { raise Ineligible }
          raise Ineligible unless node[:arguments].length == callee[:parameters].length
          args = node[:arguments].map do |argument|
            pieces, made, size = visit(argument, bindings, active)
            # Repeated parameter reads must not repeat an allocation or hide its identity.
            raise Ineligible if made || size
            [pieces, made]
          end
          @dependencies |= [name]
          visit(callee[:body], callee[:parameters].zip(args).to_h, active + [name])
        else
          raise Ineligible
        end
      else
        raise Ineligible
      end
    end
    def c(index)
      result = if !@constructed && !@length_only
        "return #{@parts.fetch(0)};"
      else
        "RTValue parts[] = {#{@parts.join(',')}}; return rt_string_join(state, #{@parts.length}, parts, #{@length_only ? 1 : 0});"
      end
      "static RTValue owned_string_#{index}(RTState *state, RTValue *arguments) { (void)state; (void)arguments; #{result} }"
    end
  end

  # Compile bounded straight-line construction into C over the same rooted
  # slots used by the VM. Only proven String callees and pure builtins qualify.
  # No bailout occurs after allocation: errors unwind this frame once.
  class OwnedGraphs
    attr_reader :dependencies, :mask
    def initialize(method, bytecode, methods)
      @method, @bytecode, @methods = method, bytecode, methods
      @dependencies, @mask, @eligible = [method[:name]], 0, false
      types = method[:parameters].each_index.to_h { |i| [i, :string] }
      built = false
      bytecode.code.each do |ins|
        dst = ins[:dst]
        case ins[:op]
        when 'RT_INT' then types[dst] = :integer
        when 'RT_LITERAL' then types[dst] = :string
        when 'RT_LOAD_SELF' then types[dst] = :self
        when 'RT_LOAD_NIL' then types[dst] = :nil
        when 'RT_BOOL' then types[dst] = :boolean
        when 'RT_MOVE' then types[dst] = types.fetch(ins[:a]) { return }
        when 'RT_ARRAY_NEW' then types[dst] = :array; built = true
        when 'RT_HASH_NEW' then types[dst] = :hash; built = true
        when 'RT_BYTESIZE'
          return unless types[ins[:a]] == :string
          types[dst] = :integer; @mask |= 1 << 9
        when 'RT_CALL'
          callee = methods[ins[:id]]
          strings = OwnedStrings.new(callee, methods)
          return unless strings.eligible? && ins[:argc] == callee[:parameters].length && ins[:arguments].all? { |i| types[i] == :string }
          @dependencies |= strings.dependencies; @mask |= strings.mask
          types[dst] = strings.length_only ? :integer : :string
        when 'RT_BUILTIN'
          if ins[:immediate] == 1
            return unless types[ins[:a]] == :hash && [:string, :integer, :boolean, :nil].include?(types[ins[:arguments][0]])
            types[dst] = types[ins[:arguments][1]]
          elsif ins[:id] == 'RT_B_TO_S' && ins[:argc] == 0 && [:integer, :string].include?(types[ins[:a]])
            @mask |= 1 << (types[ins[:a]] == :integer ? 23 : 24); types[dst] = :string
          else return
          end
        when 'RT_RETURN' then return unless types.key?(ins[:a])
        else return
        end
      end
      @eligible = built
    end
    def eligible? = @eligible
    def c(index)
      lines = []
      @bytecode.code.each do |ins|
        dst, a = "slots[#{ins[:dst]}]", "slots[#{ins[:a]}]"
        args = (ins[:arguments] || []).map { |i| "slots[#{i}]" }
        lines << "#{args.each_with_index.map { |v, i| "args[#{i}]=#{v};" }.join(' ')}" unless args.empty?
        lines << case ins[:op]
        when 'RT_INT' then "#{dst}=rt_box(INT64_C(#{ins[:immediate]}));"
        when 'RT_LITERAL'
          if ins[:immediate] == 1
            "#{dst}=rt_string_new(state,state->program->literals[#{ins[:id]}].bytes,state->program->literals[#{ins[:id]}].length,0);"
          else "#{dst}=state->literals[#{ins[:id]}];"
          end
        when 'RT_LOAD_SELF' then "#{dst}=RT_SELF;"
        when 'RT_LOAD_NIL' then "#{dst}=RT_NIL;"
        when 'RT_BOOL' then "#{dst}=#{ins[:immediate] == 1 ? 'RT_TRUE' : 'RT_FALSE'};"
        when 'RT_MOVE' then "#{dst}=#{a};"
        when 'RT_ARRAY_NEW' then "#{dst}=rt_array_new(state,#{ins[:argc]},args);"
        when 'RT_HASH_NEW' then "#{dst}=rt_hash_new(state,#{ins[:immediate]});"
        when 'RT_BUILTIN'
          ins[:immediate] == 1 ? "#{dst}=rt_hash_set(state,#{a},args[0],args[1]);" : "#{dst}=rt_builtin(state,RT_B_TO_S,#{a},0,args);"
        when 'RT_BYTESIZE' then "#{dst}=rt_box((int64_t)((RTObject *)#{a})->length);"
        when 'RT_CALL' then "#{dst}=rt_invoke(state,#{ins[:id]},#{ins[:argc]},args,0);"
        when 'RT_RETURN' then "result=#{a};"
        end
        lines << 'if(state->error) goto done;'
      end
      <<~C
        static RTValue owned_graph_#{index}(RTState *state,RTValue *arguments) {
          RTValue slots[#{@bytecode.slots}],args[16],result=RT_NIL;
          (void)args; (void)arguments;
          for(int i=0;i<#{@bytecode.slots};++i)slots[i]=RT_NIL;
          #{@method[:parameters].each_index.map { |i| "slots[#{i}]=arguments[#{i}];" }.join(' ')}
          RTRoot root={state->roots,slots,#{@bytecode.slots}};state->roots=&root;
          #{lines.join("\n")}
        done: state->roots=root.previous;return result;
        }
      C
    end
  end

  require_relative 'owned_consumers'
  require_relative 'owned_writers'

  class OwnedBuild
    def self.run(source, output, sanitize: false)
      parsed = Prism.parse_file(source)
      raise Unsupported, 'owned runtime: invalid Ruby syntax' unless parsed.success?
      top = parsed.value.statements.body
      unless top.length == 1 && top[0].is_a?(Prism::ClassNode) && !top[0].superclass &&
             (top[0].body&.body || []).all? { |node| node.is_a?(Prism::DefNode) }
        raise Unsupported, 'owned runtime: one class without inheritance; only instance definitions in its body'
      end
      frontend = OwnedFrontend.new(source)
      methods = frontend.compile
      raise Unsupported, frontend.rejected.inspect unless frontend.rejected.empty?
      raise Unsupported, 'owned runtime: at most 64 methods and 16 parameters' if methods.length > 64 || methods.any? { |m| m[:parameters].length > 16 }
      raise Unsupported, 'owned runtime: UTF-8 literals only' unless frontend.literals.all? { |literal| literal[:encoding] == 'UTF-8' }
      names = methods.map { |method| method[:name] }
      bytecodes = methods.map { |method| OwnedBytecode.new(method, names) }
      consumers = methods.map { |method| OwnedConsumer.new(method) }
      fusions = methods.map { |method| OwnedResponseFusion.new(method, methods, bytecodes, consumers) }
      writers = methods.map { |method| OwnedWriter.new(method) }
      writer_fusions = methods.map { |method| OwnedWriterFusion.new(method, methods, bytecodes, writers) }
      pipeline = SemanticPipeline.new(methods, backend: :class)
      candidates = pipeline.transform(methods) { |node| pipeline.candidate(node) }
      scalar_ir, declarations, string_functions, entries, summaries = [], [], [], [], []
      methods.each_with_index do |method, index|
        typed = pipeline.typed_paths[index]
        integer = OwnedInteger.new(candidates[index], index)
        strings = OwnedStrings.new(method, methods)
        graph = OwnedGraphs.new(method, bytecodes[index], methods)
        dependency_names, mask, kind, symbol = [method[:name]], 0, 0, nil
        # Returning a tagged argument or pooled literal is independent of its
        # dynamic type. Keep the value intact across the native boundary.
        tagged = strings.eligible? && !strings.constructed && !strings.length_only && strings.parts.length == 1
        if tagged
          dependency_names |= strings.dependencies
          mask = strings.mask
          kind = 3
          string_functions << strings.c(index)
        elsif typed.eligible?
          report = typed.report
          dependency_names |= report[:method_dependencies]
          mask, kind = typed.mask, {integer: 0, nil: 1, boolean: 2}.fetch(report[:result_type])
          symbol = "tumbler_typed_#{index}_root"
          scalar_ir << typed.compile
        elsif integer.eligible?
          mask, kind = integer.mask, {integer: 0, nil: 1, boolean: 2}.fetch(integer.result_type)
          symbol = "tumbler_owned_#{index}"
          scalar_ir << integer.compile
        elsif strings.eligible?
          dependency_names |= strings.dependencies
          mask = strings.mask
          string_functions << strings.c(index)
        end
        graph_symbol = 'NULL'
        if !symbol && !strings.eligible? && graph.eligible?
          dependency_names |= graph.dependencies; mask = graph.mask; kind = 4
          graph_symbol = "owned_graph_#{index}"; string_functions << graph.c(index)
        end
        try_symbol = 'NULL'
        if consumers[index].eligible? || fusions[index].eligible?
          analysis = consumers[index].eligible? ? consumers[index] : fusions[index]
          kind = consumers[index].eligible? ? 5 : 6
          try_symbol = "owned_#{kind == 5 ? 'consumer' : 'fused'}_#{index}"
          symbol = nil; graph_symbol = 'NULL'
          dependency_names |= analysis.dependencies; mask = analysis.mask
          string_functions << analysis.c(index)
        end
        if writers[index].eligible? || writer_fusions[index].eligible?
          analysis = writers[index].eligible? ? writers[index] : writer_fusions[index]
          kind = writers[index].eligible? ? 7 : 8
          try_symbol = "owned_writer_#{kind == 7 ? '' : 'fused_'}#{index}"
          symbol = nil; graph_symbol = 'NULL'
          dependency_names |= analysis.dependencies; mask = analysis.mask
          string_functions << analysis.c(index)
        end
        declarations << "extern int #{symbol}(int64_t *, int64_t *, int64_t *);" if symbol
        dependency_mask = dependency_names.sum { |name| 1 << names.index(name) }
        string_symbol = !symbol && strings.eligible? ? "owned_string_#{index}" : graph_symbol
        entries << "{#{symbol || 'NULL'}, #{string_symbol}, UINT64_C(#{dependency_mask}), #{mask}, #{kind}, #{try_symbol}}"
        summaries << {name: method[:name], scalar: symbol, string: string_symbol, dependencies: dependency_names,
                      core_mask: mask, slots: bytecodes[index].slots, instructions: bytecodes[index].code.length, graph: graph_symbol != 'NULL', consumer: kind == 5, fusion: kind == 6, writer: kind == 7, writer_fusion: kind == 8, try_value: try_symbol}
      end
      FileUtils.mkdir_p(output)
      literals = frontend.literals.each_with_index.map { |literal, index| "static const unsigned char literal_#{index}[] = {#{(literal[:bytes] + [0]).join(',')}};" }
      definitions = methods.each_with_index.map do |method, index|
        defaults = Array.new(method[:required], 'RT_NIL') + method[:defaults].map do |node|
          case node[:op]
          when 'nil' then 'RT_NIL'
          when 'boolean' then node[:value] ? 'RT_TRUE' : 'RT_FALSE'
          when 'integer' then "UINT64_C(#{((node[:value] << 1) | 1) & ((1 << 64) - 1)})"
          end
        end
        "{#{method[:name].to_json}, #{method[:required]}, #{method[:parameters].length}, #{bytecodes[index].slots}, #{bytecodes[index].code.length}, {#{defaults.join(',')}}, code_#{index}}"
      end
      program = <<~C
        #include "owned_runtime.h"
        #{declarations.join("\n")}
        #{literals.join("\n")}
        #{bytecodes.each_with_index.map { |bytecode, i| "static const RTInstruction code_#{i}[] = {\n#{bytecode.c}\n};" }.join("\n")}
        #{string_functions.join("\n")}
        static const RTLiteral literals[] = {#{frontend.literals.each_with_index.map { |literal, i| "{literal_#{i}, #{literal[:bytes].length}}" }.join(',')}};
        static const RTDefinition definitions[] = {#{definitions.join(",\n")}};
        static const RTNative native[] = {#{entries.join(",\n")}};
        static const RTProgram program = {#{methods.length}, #{frontend.literals.length}, definitions, literals, native, #{frontend.owner.to_json}};
        int main(int argc, char **argv) { return rt_cli(&program, argc, argv); }
      C
      File.write("#{output}/program.c", program)
      intrinsics = %w[sadd ssub smul].map { |op| "declare {i64, i1} @llvm.#{op}.with.overflow.i64(i64, i64)" }
      File.write("#{output}/methods.ll", (intrinsics + scalar_ir).join("\n"))
      flags = sanitize ? ['-fsanitize=address,undefined', '-fno-omit-frame-pointer'] : []
      invoke = lambda do |*argv|
        stdout, stderr, status = Open3.capture3(*argv)
        raise "#{argv.join(' ')}\n#{stdout}\n#{stderr}" unless status.success?
      end
      ['runtime/owned_runtime.c', "#{output}/program.c"].each_with_index do |path, i|
        invoke.call('clang', '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-Iruntime', *flags, '-emit-llvm', '-c', path, '-o', "#{output}/unit#{i}.bc")
      end
      invoke.call('llvm-link', "#{output}/unit0.bc", "#{output}/unit1.bc", "#{output}/methods.ll", '-o', "#{output}/linked.bc")
      invoke.call('opt', '-passes=default<O3>', '-S', "#{output}/linked.bc", '-o', "#{output}/optimized.ll")
      # The pinned Alpine image has GCC's sanitizer runtimes, but no Clang
      # runtime archives. Their compatible instrumentation ABI is checked by
      # the verification harness's intentional-fault capability probes.
      sanitizer_link = sanitize ? ['-fno-sanitize-link-runtime', '-lasan', '-lubsan'] : ['-static']
      invoke.call('clang', '-O3', *flags, "#{output}/optimized.ll", *sanitizer_link, '-o', "#{output}/tumbler_owned")
      manifest = {schema_version: 1, owner: frontend.owner, source_sha256: Digest::SHA256.file(source).hexdigest,
                  sanitized: sanitize, methods: summaries, bytecode: methods.zip(bytecodes).map { |m, b| {name: m[:name], code: b.code} },
                  abi: 'Tumbler tagged values; shared nonmoving heap; no CRuby linkage', build: 'LLVM default<O3> over runtime, bytecode tables and scalar/string candidates'}
      File.write("#{output}/manifest.json", JSON.pretty_generate(manifest) + "\n")
      puts JSON.generate(manifest.reject { |key, _| key == :bytecode })
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    Tumbler::OwnedBuild.run(ARGV.fetch(0), ARGV.fetch(1), sanitize: ARGV.include?('--sanitize'))
  rescue Tumbler::Unsupported => error
    warn error.message
    exit 1
  end
end
