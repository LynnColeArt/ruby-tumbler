# frozen_string_literal: true
# Experimental standalone backend. Parsing and semantic sends use the existing
# frontend; unsupported runtime operations reject the entire compilation unit.
gem 'prism', '1.8.1'
require_relative 'class_methods'
require_relative 'owned_escape'
require_relative 'owned_objects'
require_relative 'owned_object_leaves'
require_relative 'owned_object_borrow'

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
    EXCEPTIONS = {'TypeError'=>1, 'ArgumentError'=>2, 'NoMethodError'=>3, 'RuntimeError'=>4,
                  'FrozenError'=>5, 'NoMemoryError'=>6, 'SystemStackError'=>7, 'Interrupt'=>8,
                  'RangeError'=>10, 'IndexError'=>11, 'LocalJumpError'=>12, 'IOError'=>13}.freeze
    STANDARD = [1,2,3,4,5,10,11,12,13].freeze
    def block_parameter_supported?(parameter) = !parameter.name.nil?
    # The standalone runtime has no VM factory or chilled warning state yet.
    def chilled_literals_supported? = false
    def module_owners_supported? = false
    def predicate_blocks_supported? = false
    def positional_block(node)
      reject(node, 'blocks require zero or one plain positional parameter') if node.parameters && !node.parameters.is_a?(Prism::BlockParametersNode)
      params = node.parameters&.parameters
      if params && (!params.optionals.empty? || params.rest || !params.posts.empty? || !params.keywords.empty? || params.keyword_rest || params.block || params.requireds.length > 1 || params.requireds.any? { |p| !p.is_a?(Prism::RequiredParameterNode) })
        reject(node, 'blocks require zero or one plain positional parameter')
      end
      {op: 'closure', lambda: false, parameters: (params&.requireds || []).map { |p| p.name.to_s }, locals: node.locals.map(&:to_s), body: expression(node.body), line: node.location.start_line}
    end
    def exception_mask(node)
      reject(node, 'rescue requires a reviewed built-in exception constant') unless node.is_a?(Prism::ConstantReadNode)
      ids = case node.name.to_s
            when 'StandardError' then STANDARD
            when 'Exception' then EXCEPTIONS.values
            when 'RuntimeError' then [4,5]
            when 'NameError' then [3]
            else [EXCEPTIONS.fetch(node.name.to_s) { reject(node, 'unsupported exception class') }]
            end
      ids.sum { |id| 1 << id }
    end
    def expression(node)
      case node
      when Prism::YieldNode
        args = node.arguments&.arguments || []
        reject(node, 'yield requires plain positional values') if args.any? { |a| a.is_a?(Prism::SplatNode) || a.is_a?(Prism::KeywordHashNode) }
        return {op: 'yield', arguments: args.map { |a| expression(a) }, line: node.location.start_line}
      when Prism::LambdaNode
        reject(node, 'numbered/implicit lambda parameters are unsupported') if node.parameters && !node.parameters.is_a?(Prism::BlockParametersNode)
        params = node.parameters&.parameters
        if params && (!params.optionals.empty? || params.rest || !params.posts.empty? || !params.keywords.empty? || params.keyword_rest || params.block || params.requireds.any? { |p| !p.is_a?(Prism::RequiredParameterNode) })
          reject(node, 'lambdas require plain required positional parameters')
        end
        return {op: 'closure', parameters: (params&.requireds || []).map { |p| p.name.to_s }, locals: node.locals.map(&:to_s), body: expression(node.body), line: node.location.start_line}
      when Prism::LocalVariableReadNode
        return {op: 'read', name: node.name.to_s, depth: node.depth, line: node.location.start_line}
      when Prism::LocalVariableWriteNode
        return {op: 'write', name: node.name.to_s, depth: node.depth, value: expression(node.value), line: node.location.start_line}
      when Prism::BeginNode
        clauses = []; clause = node.rescue_clause
        while clause
          reject(clause, 'exception objects/bindings are not supported yet') if clause.reference
          mask = clause.exceptions.empty? ? STANDARD.sum { |id| 1 << id } : clause.exceptions.map { |e| exception_mask(e) }.reduce(0, :|)
          clauses << {mask: mask, body: expression(clause.statements)}
          clause = clause.subsequent
        end
        return {op: 'protected', body: expression(node.statements), rescues: clauses,
                otherwise: node.else_clause && expression(node.else_clause.statements),
                cleanup: node.ensure_clause && expression(node.ensure_clause.statements), line: node.location.start_line}
      when Prism::CallNode
        if node.name == :block_given? && !node.receiver && !node.arguments && !node.block
          return {op: 'block_given', line: node.location.start_line}
        end
        if node.block
          reject(node, 'block sends require ordinary positional calls') if node.safe_navigation? || node.attribute_write? || (node.arguments&.arguments || []).any? { |a| a.is_a?(Prism::SplatNode) || a.is_a?(Prism::KeywordHashNode) }
          block = case node.block
                  when Prism::BlockNode then positional_block(node.block)
                  when Prism::BlockArgumentNode then expression(node.block.expression)
                  else reject(node, 'unsupported block forwarding')
                  end
          explicit = node.receiver && !node.receiver.is_a?(Prism::SelfNode)
          return {op: 'ruby_send', name: node.name.to_s, receiver: explicit ? expression(node.receiver) : {op: 'self'},
                  dispatch: explicit ? 'explicit' : node.receiver ? 'self' : 'implicit', arguments: (node.arguments&.arguments || []).map { |a| expression(a) },
                  block: block, keywords: [], context: false, line: node.location.start_line}
        end
        if !node.receiver && node.name == :raise
          args = node.arguments&.arguments || []
          reject(node, 'raise requires a reviewed exception constant or literal String; no blocks') unless !node.block && args.length == 1
          arg = args.first
          id = arg.is_a?(Prism::StringNode) ? 4 : (arg.is_a?(Prism::ConstantReadNode) && EXCEPTIONS[arg.name.to_s])
          reject(node, 'unsupported raise operand (bare reraising is not implemented)') unless id
          return {op: 'raise', error: id, line: node.location.start_line}
        end
      end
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
    attr_reader :code, :slots, :cell_mask, :captures, :handler_capacity, :pending_capacity, :parameter_count
    def initialize(method, names, closures = [], parent = nil, borrow_sites = [], borrowed = false)
      @names, @code, @closures, @parent, @captures = names, [], closures, parent, {}
      locals = (method[:parameters] + method[:locals]).uniq
      @locals = locals.each_with_index.to_h
      @slots = locals.length
      @parameter_count = method[:parameters].length
      @boxed, @binding_accesses, @dynamic = [], [], []
      @borrow_sites, @borrowed = borrow_sites, borrowed
      @block_parameter = method[:block_parameter]
      if method[:block_parameter]
        block = slot
        emit('RT_LOAD_BLOCK', dst: block)
        binding = @locals.fetch(method[:block_parameter])
        @binding_accesses << [emit('RT_MOVE', dst: binding, a: block), binding, 0, true]
      end
      result = expression(method[:body])
      emit('RT_RETURN', a: result)
      raise Unsupported, 'captured locals must be among the first 64 local slots' if @boxed.any? { |i| i >= 64 }
      @cell_mask = @boxed.sum { |i| 1 << i }
      @binding_accesses.each do |index, binding, depth, write|
        if depth > 0 || @boxed.include?(binding) || @dynamic.include?(binding)
          dynamic = depth.zero? && @dynamic.include?(binding) && !@boxed.include?(binding)
          @code[index][:op] = dynamic ? (write ? 'RT_BIND_SET' : 'RT_BIND_GET') : (write ? 'RT_CELL_SET' : 'RT_CELL_GET')
          if write
            @code[index][:b] = @code[index].delete(:a)
            @code[index][:a] = @code[index].delete(:dst)
          end
        end
      end
      # A static upper bound keeps ordinary VM frames from paying for 64
      # handlers and pending exceptions when they have no protected region.
      @handler_capacity = [[@code.count { |i| i[:op] == 'RT_PROTECT' }, 64].min, 1].max
      @pending_capacity = [[@code.count { |i| i[:op] == 'RT_ENSURE_ENTER' }, 64].min, 1].max
      raise Unsupported, 'owned runtime: at most 512 value slots' if @slots > 512
    end
    def binding_slot(name, depth)
      if depth.zero?
        return @locals.fetch(name)
      end
      raise Unsupported, 'invalid outer local depth' unless @parent
      key = [name, depth]
      @captures[key] ||= {slot: slot, source: @parent.capture_binding(name, depth - 1, @borrowed)}
      @captures.fetch(key)[:slot]
    end
    def capture_binding(name, depth, borrowed = false)
      binding = binding_slot(name, depth)
      (borrowed ? @dynamic : @boxed).push(binding) if depth.zero?
      @boxed.uniq!
      binding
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
    def block_binding?(name, depth)
      depth.zero? ? @block_parameter == name : @parent && @parent.block_binding?(name, depth - 1)
    end
    def expression(node, forwarding: false, discarded: false)
      dst = slot
      case node[:op]
      when 'integer' then emit('RT_INT', dst: dst, immediate: node[:value])
      when 'boolean' then emit('RT_BOOL', dst: dst, immediate: node[:value] ? 1 : 0)
      when 'nil' then emit('RT_LOAD_NIL', dst: dst)
      when 'self' then emit(@names.is_a?(OwnedObjectNames) ? 'RT_RECEIVER' : 'RT_LOAD_SELF', dst: dst)
      when 'class_value' then emit('RT_CLASS_VALUE', dst: dst, id: node[:id])
      when 'ivar_read'
        raise Unsupported, 'owned runtime: instance variables require --objects' unless @names.is_a?(OwnedObjectNames)
        emit('RT_IVAR_GET', dst: dst, id: node[:id])
      when 'ivar_write'
        raise Unsupported, 'owned runtime: instance variables require --objects' unless @names.is_a?(OwnedObjectNames)
        value = expression(node[:value])
        emit('RT_IVAR_SET', dst: dst, a: value, id: node[:id])
      when 'block_given' then emit('RT_BLOCK_GIVEN', dst: dst)
      when 'yield'
        args = node[:arguments].map { |v| expression(v) }
        raise Unsupported, 'yield is limited to 16 values' if args.length > 16
        emit('RT_YIELD', dst: dst, argc: args.length, arguments: args)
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
      when 'read'
        depth = node.fetch(:depth, 0)
        binding = binding_slot(node[:name], depth)
        if @names.is_a?(OwnedObjectNames) && block_binding?(node[:name], depth) && !forwarding && !discarded
          emit('RT_BLOCK_PROC', dst: dst, a: binding)
        else
          index = emit('RT_MOVE', dst: dst, a: binding)
          @binding_accesses << [index, binding, depth, false]
        end
      when 'write'
        value = expression(node[:value])
        binding = binding_slot(node[:name], node.fetch(:depth, 0))
        index = emit('RT_MOVE', dst: binding, a: value)
        @binding_accesses << [index, binding, node.fetch(:depth, 0), true]
        emit('RT_MOVE', dst: dst, a: value)
      when 'sequence'
        value = node[:body].each_with_index.map { |child, i| expression(child, discarded: discarded || i < node[:body].length-1) }.last
        value ? emit('RT_MOVE', dst: dst, a: value) : emit('RT_LOAD_NIL', dst: dst)
      when 'if'
        condition = expression(node[:condition])
        branch = emit('RT_BRANCH', a: condition)
        yes = expression(node[:then], discarded: discarded)
        emit('RT_MOVE', dst: dst, a: yes)
        jump = emit('RT_JUMP')
        @code[branch][:id] = @code.length
        no = expression(node[:else], discarded: discarded)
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
        expression(node[:body], discarded: true)
        emit('RT_JUMP', id: check)
        @code[branch][:id] = @code.length
        emit('RT_LOAD_NIL', dst: dst)
      when 'local_each'
        receiver = expression(node[:receiver])
        cursor = slot; item = slot
        emit('RT_EACH_START', a: receiver, dst: cursor)
        check = @code.length
        step = emit('RT_EACH_NEXT', a: receiver, b: cursor, dst: item)
        emit('RT_LOCAL_ENTER')
        (node[:locals] - node[:parameters]).each { |name| emit('RT_LOAD_NIL', dst: @locals.fetch(name)) }
        node[:parameters].each { |name| emit('RT_MOVE', dst: @locals.fetch(name), a: item) }
        expression(node[:body])
        emit('RT_LOCAL_EXIT')
        emit('RT_JUMP', id: check)
        @code[step][:id] = @code.length
        emit('RT_MOVE', dst: dst, a: receiver)
      when 'local_closure_call'
        arguments = node[:arguments].map { |child| expression(child) }
        if arguments.length != node[:parameters].length
          emit('RT_RAISE', id: 2)
        else
          emit('RT_LOCAL_ENTER')
          (node[:locals] - node[:parameters]).each { |name| emit('RT_LOAD_NIL', dst: @locals.fetch(name)) }
          node[:parameters].zip(arguments).each { |name, value| emit('RT_MOVE', dst: @locals.fetch(name), a: value) }
          value = expression(node[:body])
          emit('RT_MOVE', dst: dst, a: value)
          emit('RT_LOCAL_EXIT')
        end
      when 'closure'
        id = @closures.length
        @closures << nil
        child_method = {parameters: node[:parameters], locals: node[:locals], body: node[:body], lambda: node.fetch(:lambda, true)}
        raise Unsupported, 'lambdas are limited to 16 parameters' if node[:parameters].length > 16
        child = OwnedBytecode.new(child_method, @names, @closures, self, @borrow_sites)
        raise Unsupported, 'lambdas are limited to 16 captured cells' if child.captures.length > 16
        @closures[id] = [child_method, child]
        emit('RT_CLOSURE_NEW', dst: dst, id: id, argc: child.captures.length, arguments: child.captures.values.map { |c| c[:source] }, immediate: @names.is_a?(OwnedObjectNames) && node[:lambda] == false ? 1 : 0)
      when 'raise' then emit('RT_RAISE', id: node[:error])
      when 'protected'
        outer = emit('RT_PROTECT') if node[:cleanup]
        inner = emit('RT_PROTECT') unless node[:rescues].empty?
        body = expression(node[:body], discarded: discarded || !!node[:otherwise])
        emit('RT_MOVE', dst: dst, a: body)
        emit('RT_UNPROTECT') if inner
        if node[:otherwise]
          other = expression(node[:otherwise], discarded: discarded); emit('RT_MOVE', dst: dst, a: other)
        end
        skip = emit('RT_JUMP') if inner
        if inner
          @code[inner][:id] = @code.length
          exits = []
          node[:rescues].each do |clause|
            match = emit('RT_RESCUE', immediate: clause[:mask])
            value = expression(clause[:body], discarded: discarded); emit('RT_MOVE', dst: dst, a: value)
            exits << emit('RT_JUMP')
            @code[match][:id] = @code.length
          end
          emit('RT_PROPAGATE')
          ([skip] + exits).each { |i| @code[i][:id] = @code.length }
        end
        if outer
          emit('RT_UNPROTECT')
          @code[outer][:id] = @code.length
          emit('RT_ENSURE_ENTER')
          expression(node[:cleanup], discarded: true)
          emit('RT_ENSURE_EXIT')
        end
      when 'ruby_send'
        raise Unsupported, 'owned runtime: keyword/context send' unless node[:keywords].empty? && !node[:context]
        receiver = expression(node[:receiver])
        arguments = node[:arguments].map { |child| expression(child) }
        passed_block = node[:block] && !node[:borrow_block] && expression(node[:block], forwarding: true)
        raise Unsupported, 'owned runtime: at most 16 arguments' if arguments.length > 16
        if @names.is_a?(OwnedObjectNames)
          operator = Frontend::OPERATORS.index(node[:name].to_sym)
          if node[:borrow_block]
            block = node[:block]
            id = @closures.length
            @closures << nil
            child_method = {parameters: block[:parameters], locals: block[:locals], body: block[:body], lambda: false}
            child = OwnedBytecode.new(child_method, @names, @closures, self, @borrow_sites, true)
            raise Unsupported, 'borrowed blocks are limited to 16 captures' if child.captures.length > 16
            @closures[id] = [child_method, child]
            site = @borrow_sites.length
            @borrow_sites << {closure: id, captures: child.captures.values.map { |c| c[:source] }, bodies: node[:borrow_bodies]}
            emit('RT_SEND_BORROW', dst: dst, a: site, b: receiver, id: @names.selector(node[:name]), argc: arguments.length, arguments: arguments, immediate: node[:dispatch] == 'explicit' ? 1 : 0)
          elsif operator && node[:dispatch] == 'explicit' && arguments.length == 1 && !passed_block
            emit('RT_OBJECT_OPERATOR', dst: dst, a: receiver, b: arguments.first, id: operator, immediate: @names.selector(node[:name]))
          else
            emit('RT_SEND', dst: dst, a: receiver, b: passed_block || 0, id: @names.selector(node[:name]), argc: arguments.length, arguments: arguments, immediate: (node[:dispatch] == 'explicit' ? 1 : 0) | (passed_block ? 2 : 0))
          end
        elsif %w[implicit self].include?(node[:dispatch]) && @names.include?(node[:name])
          if node[:borrow_block]
            block = node[:block]
            id = @closures.length
            @closures << nil
            child_method = {parameters: block[:parameters], locals: block[:locals], body: block[:body], lambda: false}
            child = OwnedBytecode.new(child_method, @names, @closures, self, @borrow_sites, true)
            raise Unsupported, 'borrowed blocks are limited to 16 captures' if child.captures.length > 16
            @closures[id] = [child_method, child]
            site = @borrow_sites.length
            @borrow_sites << {closure: id, captures: child.captures.values.map { |c| c[:source] }}
            emit('RT_CALL_BORROW', dst: dst, a: site, id: @names.index(node[:name]), argc: arguments.length, arguments: arguments)
          else
            emit(passed_block ? 'RT_CALL_BLOCK' : 'RT_CALL', dst: dst, a: passed_block || 0, id: @names.index(node[:name]), argc: arguments.length, arguments: arguments)
          end
        elsif node[:dispatch] == 'explicit' && node[:name] == 'each' && arguments.empty?
          emit('RT_EACH', dst: dst, a: receiver, b: passed_block || 0, immediate: passed_block ? 1 : 0)
        elsif passed_block
          raise Unsupported, 'blocks are supported on compiled methods and Array#each only'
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
  require_relative 'owned_activations'

  class OwnedBuild
    def self.run(source, output, sanitize: false, profile: false, registers: false, compact: false, live_bindings: false, objects: false)
      compact ||= live_bindings
      registers ||= compact
      parsed = Prism.parse_file(source)
      raise Unsupported, 'owned runtime: invalid Ruby syntax' unless parsed.success?
      top = parsed.value.statements.body
      unless objects || (top.length == 1 && top[0].is_a?(Prism::ClassNode) && !top[0].superclass &&
             (top[0].body&.body || []).all? { |node| node.is_a?(Prism::DefNode) })
        raise Unsupported, 'owned runtime: one class without inheritance; only instance definitions in its body'
      end
      raise Unsupported, 'owned runtime: overriding Kernel#raise is not supported' if !objects && (top[0].body&.body || []).any? { |node| node.name == :raise }
      frontend = objects ? OwnedObjects.new(source, top) : OwnedFrontend.new(source)
      methods = objects ? frontend.methods : frontend.compile
      raise Unsupported, frontend.rejected.inspect if !objects && !frontend.rejected.empty?
      raise Unsupported, 'owned runtime: at most 64 methods and 16 parameters' if methods.length > 64 || methods.any? { |m| m[:parameters].length > 16 }
      raise Unsupported, 'owned runtime: UTF-8 literals only' unless frontend.literals.all? { |literal| literal[:encoding] == 'UTF-8' }
      names = objects ? frontend.names : methods.map { |method| method[:name] }
      closures = []
      bytecodes = methods.map { |method| OwnedBytecode.new(method, names, closures) }
      raise Unsupported, 'at most 256 lambda bodies' if closures.length > 256
      borrow_sites = []
      escape_plans = methods.map { |m| objects ? OwnedObjectBorrow.new(m, methods) : OwnedEscape.new(m, methods) }
      escape_bytecodes = escape_plans.each_with_index.map do |plan, i|
        next bytecodes[i] if plan.report[:elided].empty?
        saved = closures.length
        saved_sites = borrow_sites.length
        begin
          code = OwnedBytecode.new(plan.method, names, closures, nil, borrow_sites)
          if closures.length > 256 || code.code.count { |n| n[:op] == 'RT_PROTECT' } > 64 || code.code.count { |n| n[:op] == 'RT_ENSURE_ENTER' } > 64
            raise Unsupported, 'local expansion exceeds closure/handler resource bounds'
          end
          code
        rescue Unsupported => error
          closures.slice!(saved..)
          borrow_sites.slice!(saved_sites..)
          plan.report[:fallback] = error.message
          plan.report[:elided] = []
          bytecodes[i]
        end
      end
      object_leaves = methods.zip(bytecodes).map { |m, b| objects ? OwnedObjectLeaf.new(m, b) : nil }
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
        entries << "{#{symbol || 'NULL'}, #{string_symbol}, UINT64_C(#{dependency_mask}), #{mask}, #{kind}, #{try_symbol}, #{object_leaves[index]&.report&.fetch(:eligible) ? "owned_object_leaf_#{index}" : 'NULL'}}"
        summaries << {name: method[:name], scalar: symbol, string: string_symbol, dependencies: dependency_names,
                      escape: escape_plans[index].report, object_leaf: object_leaves[index]&.report, core_mask: mask, slots: bytecodes[index].slots, instructions: bytecodes[index].code.length, graph: graph_symbol != 'NULL', consumer: kind == 5, fusion: kind == 6, writer: kind == 7, writer_fusion: kind == 8, try_value: try_symbol}
      end
      FileUtils.mkdir_p(output)
      literals = frontend.literals.each_with_index.map { |literal, index| "static const unsigned char literal_#{index}[] = {#{(literal[:bytes] + [0]).join(',')}};" }
      activation = OwnedActivation.new(registers: registers, borrow_sites: borrow_sites, compact: compact, live_bindings: live_bindings)
      activation_sources = []
      activation_symbols = {}
      escape_bytecodes.each_with_index do |code, index|
        symbol = "owned_activation_method_#{index}"
        activation_source = activation.c(code, symbol)
        activation_sources << activation_source if activation_source
        activation_symbols[code.object_id] = activation_source ? symbol : 'NULL'
      end
      closures.each_with_index do |(_, code), index|
        symbol = "owned_activation_closure_#{index}"
        activation_source = activation.c(code, symbol)
        activation_sources << activation_source if activation_source
        activation_symbols[code.object_id] = activation_source ? symbol : 'NULL'
      end
      make_definitions = lambda do |codes, prefix|
        methods.each_with_index.map do |method, index|
          defaults = Array.new(method[:required], 'RT_NIL') + method[:defaults].map do |node|
            case node[:op]
            when 'nil' then 'RT_NIL'
            when 'boolean' then node[:value] ? 'RT_TRUE' : 'RT_FALSE'
            when 'integer' then "UINT64_C(#{((node[:value] << 1) | 1) & ((1 << 64) - 1)})"
            end
          end
          "{#{method[:name].to_json}, #{method[:required]}, #{method[:parameters].length}, #{codes[index].slots}, #{codes[index].code.length}, {#{defaults.join(',')}}, #{prefix}_#{index}, UINT64_C(#{codes[index].cell_mask}), 0, {0}, #{codes[index].handler_capacity}, #{codes[index].pending_capacity}, 1, #{prefix == 'escape_code' ? activation_symbols.fetch(codes[index].object_id) : 'NULL'}}"
        end
      end
      definitions = make_definitions.call(bytecodes, 'code')
      escape_definitions = make_definitions.call(escape_bytecodes, 'escape_code')
      closure_definitions = closures.each_with_index.map do |(method, bytecode), i|
        "{\"lambda\", #{method[:parameters].length}, #{method[:parameters].length}, #{bytecode.slots}, #{bytecode.code.length}, {0}, closure_code_#{i}, UINT64_C(#{bytecode.cell_mask}), #{bytecode.captures.length}, {#{bytecode.captures.empty? ? '0' : bytecode.captures.values.map { |c| c[:slot] }.join(',')}}, #{bytecode.handler_capacity}, #{bytecode.pending_capacity}, #{method.fetch(:lambda, true) ? 1 : 0}, #{activation_symbols.fetch(bytecode.object_id)}}"
      end
      program = <<~C
        #include "owned_runtime.h"
        #include "owned_activation.h"
        #define rt_kind rt_value_kind
        #define rt_object_value(value) ((RTObject *)(value))
        #{activation_sources.join("\n")}
        #undef rt_kind
        #undef rt_object_value
        #{declarations.join("\n")}
        #{literals.join("\n")}
        #{bytecodes.each_with_index.map { |bytecode, i| "static const RTInstruction code_#{i}[] = {\n#{bytecode.c}\n};" }.join("\n")}
        #{escape_bytecodes.each_with_index.map { |b, i| "static const RTInstruction escape_code_#{i}[] = {\n#{b.c}\n};" }.join("\n")}
        #{closures.each_with_index.map { |(_, b), i| "static const RTInstruction closure_code_#{i}[] = {\n#{b.c}\n};" }.join("\n")}
        #{object_leaves.each_with_index.filter_map { |leaf, i| "static const int object_leaf_code_#{i}[]={#{bytecodes[i].code.map { |ins| ins[:op] }.join(',')}};\n#{leaf.c(i)}" if leaf&.report&.fetch(:eligible) }.join("\n")}
        #{string_functions.join("\n")}
        static const RTLiteral literals[] = {#{frontend.literals.each_with_index.map { |literal, i| "{literal_#{i}, #{literal[:bytes].length}}" }.join(',')}};
        static const RTDefinition definitions[] = {#{definitions.join(",\n")}};
        static const RTDefinition escape_definitions[] = {#{escape_definitions.join(",\n")}};
        static const RTNative native[] = {#{entries.join(",\n")}};
        static const RTDefinition closures[] = {#{closure_definitions.empty? ? '{0}' : closure_definitions.join(",\n")}};
        static const RTBorrowSite borrow_sites[] = {#{borrow_sites.empty? ? '{0}' : borrow_sites.map { |site| "{#{site[:closure]}, #{site[:captures].length}, {#{site[:captures].empty? ? '0' : site[:captures].join(',')}}, UINT64_C(#{site.fetch(:bodies, 0)})}" }.join(',')}};
        #{objects ? frontend.c : ''}
        static const RTProgram program = {#{methods.length}, #{frontend.literals.length}, definitions, literals, native, #{frontend.owner.to_json}, #{closures.length}, closures, escape_definitions, borrow_sites, #{objects ? '&object_classes' : 'NULL'}, UINT64_C(#{objects ? escape_plans.first.mask : 0})};
        int main(int argc, char **argv) { return rt_cli(&program, argc, argv); }
      C
      File.write("#{output}/program.c", program)
      intrinsics = %w[sadd ssub smul].map { |op| "declare {i64, i1} @llvm.#{op}.with.overflow.i64(i64, i64)" }
      File.write("#{output}/methods.ll", (intrinsics + scalar_ir).join("\n"))
      flags = sanitize ? ['-fsanitize=address,undefined', '-fno-omit-frame-pointer'] : []
      frontend_flags = flags + (profile ? ['-DTUMBLER_PROFILE=1'] : [])
      invoke = lambda do |*argv|
        stdout, stderr, status = Open3.capture3(*argv)
        raise "#{argv.join(' ')}\n#{stdout}\n#{stderr}" unless status.success?
      end
      ['runtime/owned_runtime.c', "#{output}/program.c"].each_with_index do |path, i|
        invoke.call('clang', '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-Iruntime', *frontend_flags, '-emit-llvm', '-c', path, '-o', "#{output}/unit#{i}.bc")
      end
      invoke.call('llvm-link', "#{output}/unit0.bc", "#{output}/unit1.bc", "#{output}/methods.ll", '-o', "#{output}/linked.bc")
      invoke.call('opt', '-passes=default<O3>', '-S', "#{output}/linked.bc", '-o', "#{output}/optimized.ll")
      # The pinned Alpine image has GCC's sanitizer runtimes, but no Clang
      # runtime archives. Their compatible instrumentation ABI is checked by
      # the verification harness's intentional-fault capability probes.
      sanitizer_link = sanitize ? ['-fno-sanitize-link-runtime', '-lasan', '-lubsan'] : ['-static']
      invoke.call('clang', '-O3', *flags, "#{output}/optimized.ll", *sanitizer_link, '-o', "#{output}/tumbler_owned")
      manifest = {schema_version: 1, owner: frontend.owner, source_sha256: Digest::SHA256.file(source).hexdigest,
                  sanitized: sanitize, profiled: profile, objects: objects, classes: objects ? frontend.classes : nil, ivars: objects ? frontend.ivars : nil, register_activations: registers, compact_checkpoints: compact, live_bindings: live_bindings, native_activations: activation.report, closure_bodies: closures.length, methods: summaries, bytecode: methods.zip(bytecodes).map { |m, b| {name: m[:name], code: b.code} },
                  abi: 'Tumbler tagged values; shared nonmoving heap; no CRuby linkage', build: 'LLVM default<O3> over runtime, bytecode tables and scalar/string candidates'}
      File.write("#{output}/manifest.json", JSON.pretty_generate(manifest) + "\n")
      puts JSON.generate(manifest.reject { |key, _| key == :bytecode })
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    Tumbler::OwnedBuild.run(ARGV.fetch(0), ARGV.fetch(1), sanitize: ARGV.include?('--sanitize'), profile: ARGV.include?('--profile'), registers: ARGV.include?('--register-activations'), compact: ARGV.include?('--compact-checkpoints'), live_bindings: ARGV.include?('--live-bindings'), objects: ARGV.include?('--objects'))
  rescue Tumbler::Unsupported => error
    warn error.message
    exit 1
  end
end
