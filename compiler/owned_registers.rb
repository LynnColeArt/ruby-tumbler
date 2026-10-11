# frozen_string_literal: true
require_relative 'owned_checkpoints'

module Tumbler
  # Ruby-aware placement, before LLVM's SSA construction. Only bindings whose
  # addresses are observable live in an array; all other slots are C variables.
  # The collector is nonmoving, so checkpoint copies do not need reloading.
  class OwnedRegisters
    PURE = %w[RT_INT RT_MOVE RT_CELL_GET RT_BIND_GET RT_CELL_SET RT_BIND_SET
              RT_LOCAL_ENTER RT_LOCAL_EXIT RT_PROTECT RT_UNPROTECT RT_RESCUE
              RT_PROPAGATE RT_RAISE RT_ENSURE_ENTER RT_ENSURE_EXIT RT_BOOL
              RT_LOAD_NIL RT_LOAD_SELF RT_RECEIVER RT_CLASS_VALUE RT_IVAR_GET RT_IVAR_SET RT_LOAD_BLOCK RT_BLOCK_GIVEN
              RT_EACH_START RT_EACH_NEXT RT_BYTESIZE RT_JUMP RT_BRANCH RT_RETURN].freeze
    COLLECTING = %w[RT_LITERAL RT_CLOSURE_NEW RT_YIELD RT_EACH RT_OPERATOR
                    RT_ARRAY_NEW RT_HASH_NEW RT_BUILTIN RT_CALL_BORROW
                    RT_CALL RT_CALL_BLOCK RT_CALLBACK_CALL RT_SEND RT_OBJECT_OPERATOR RT_SEND_BORROW RT_BLOCK_PROC].freeze
    def initialize(bytecode, borrow_sites, compact: false, live_bindings: false)
      @bytecode, @code, @sites = bytecode, bytecode.code, borrow_sites
      unknown = @code.map { |i| i[:op] }.uniq - PURE - COLLECTING
      raise Unsupported, "unclassified root effects: #{unknown.join(',')}" unless unknown.empty?
      @bindings = bytecode.captures.values.map { |c| c[:slot] }
      bytecode.slots.times { |i| @bindings << i if bytecode.cell_mask[i] == 1 }
      @code.each do |i|
        @bindings << i[:a] if %w[RT_CELL_GET RT_BIND_GET RT_CELL_SET RT_BIND_SET RT_BLOCK_PROC].include?(i[:op])
        @bindings.concat(i[:arguments]) if i[:op] == 'RT_CLOSURE_NEW'
        @bindings.concat(@sites.fetch(i[:a])[:captures]) if %w[RT_CALL_BORROW RT_SEND_BORROW].include?(i[:op])
      end
      @bindings = @bindings.uniq.sort
      @live_bindings = live_bindings && @bindings.length <= 64
      @binding_strategy = live_bindings ? (@live_bindings ? 'live-mask' : 'persistent-overflow') : 'persistent'
      @locations = bytecode.slots.times.to_h { |i| [i, @bindings.include?(i) ? "bindings[#{@bindings.index(i)}]" : "v#{i}"] }
      @normal = @code.each_with_index.map do |ins, pc|
        case ins[:op]
        when 'RT_RETURN' then []
        when 'RT_JUMP' then [ins[:id]]
        when 'RT_BRANCH', 'RT_RESCUE', 'RT_EACH_NEXT' then [pc+1, ins[:id]]
        else [pc+1]
        end.select { |target| target < @code.length }
      end
      # Carry the actual handler stack through both ordinary and exceptional
      # edges. Polling may raise before every operation, including pure moves.
      @exceptions = Array.new(@code.length) { [] }
      seen = {}; queue = [[0, []]]
      until queue.empty?
        pc, stack = queue.pop
        next if seen[[pc, stack]]
        raise Unsupported, 'native root analysis exceeded handler-state budget' if seen.length >= 65536
        seen[[pc, stack]] = true
        ins = @code.fetch(pc)
        if stack.any?
          target = stack.last
          @exceptions[pc] |= [target]
          queue << [target, stack[0...-1]]
        end
        following = case ins[:op]
                    when 'RT_PROTECT' then stack + [ins[:id]]
                    when 'RT_UNPROTECT' then stack[0...-1]
                    else stack
                    end
        @normal[pc].each { |target| queue << [target, following] }
      end
      @live = Array.new(@code.length) { [] }
      loop do
        changed = false
        (@code.length-1).downto(0) do |pc|
          ins = @code[pc]
          uses = Array(ins[:arguments])
          uses += case ins[:op]
                  when 'RT_IVAR_SET', 'RT_MOVE', 'RT_CELL_GET', 'RT_BIND_GET', 'RT_BLOCK_PROC', 'RT_EACH_START', 'RT_BYTESIZE', 'RT_BUILTIN', 'RT_CALLBACK_CALL', 'RT_CALL_BLOCK', 'RT_BRANCH', 'RT_RETURN' then [ins[:a]]
                  when 'RT_CELL_SET', 'RT_BIND_SET', 'RT_EACH_NEXT', 'RT_OPERATOR', 'RT_OBJECT_OPERATOR' then [ins[:a], ins[:b]]
                  when 'RT_SEND' then [ins[:a]] + ((ins[:immediate] & 2) == 2 ? [ins[:b]] : [])
                  when 'RT_EACH' then [ins[:a]] + (ins[:immediate] == 1 ? [ins[:b]] : [])
                  when 'RT_CALL_BORROW' then @sites.fetch(ins[:a])[:captures]
                  when 'RT_SEND_BORROW' then @sites.fetch(ins[:a])[:captures] + [ins[:b]]
                  else []
                  end
          # EACH_NEXT does not write dst/cursor on its exhausted branch.
          defs = ins[:op] == 'RT_EACH_NEXT' ? [] : Array(ins[:dst])
          ordinary = @normal[pc].flat_map { |next_pc| @live[next_pc] } - defs
          exceptional = @exceptions[pc].flat_map { |next_pc| @live[next_pc] }
          live = (uses + ordinary + exceptional).uniq.sort
          changed ||= live != @live[pc]
          @live[pc] = live
        end
        break unless changed
      end
      @checkpoints = @code.each_with_index.filter_map do |ins, pc|
        pc unless PURE.include?(ins[:op]) || (ins[:op] == 'RT_LITERAL' && ins.fetch(:immediate, 0).zero?)
      end
      initial = bytecode.cell_mask.zero? ? [] : [@live[0]]
      @root_capacity = (initial + @checkpoints.map { |pc| @live[pc] }).map { |live| (live - @bindings).length + 1 }.max || 1
      @compact = OwnedCheckpoints.new(bytecode, @bindings, @normal, @exceptions, @live, @checkpoints, @locations) if compact
      @root_capacity = @compact.capacity if @compact
    end

    def roots(live)
      values = (live - @bindings).map { |i| @locations.fetch(i) } + ['block']
      values.each_with_index.map { |value, i| "roots[#{i}]=#{value};" }.join + "frame.count=#{values.length};"
    end
    def checkpoint(pc)
      return '' unless @checkpoints.include?(pc)
      text = @compact ? @compact.checkpoint(pc) : roots(@live[pc])
      text += "binding_roots.mask=UINT64_C(#{binding_mask(@live[pc])});" if @live_bindings && @bindings.any?
      text
    end
    def binding_mask(live)
      @bindings.each_with_index.sum { |slot, index| live.include?(slot) ? 1 << index : 0 }
    end
    def prologue
      b = @bytecode
      variables = @locations.reject { |i, _| @bindings.include?(i) }.values
      <<~C
        if(state->depth>=128){rt_fail(state,7,NULL);return RT_NIL;}
        RTValue bindings[#{[@bindings.length, 1].max}];
        for(int i=0;i<#{@bindings.length};++i)bindings[i]=RT_NIL;
        #{variables.map { |v| "RTValue #{v}=RT_NIL;(void)#{v};" }.join}
        #{b.parameter_count.times.map { |i| "#{@locations.fetch(i)}=parameters[#{i}];" }.join}
        (void)parameters;(void)block;
        RTValue roots[#{@root_capacity}];
        RTRoot frame={state->roots,roots,0};
        #{@bindings.empty? ? 'state->roots=&frame;' : (@live_bindings ? "RTBindingRoots binding_roots={bindings,UINT64_C(#{(1 << @bindings.length)-1})};RTRoot binding_frame={&frame,(RTValue *)&binding_roots,RT_ROOT_MASKED};state->roots=&binding_frame;" : "RTRoot binding_frame={&frame,bindings,#{@bindings.length}};state->roots=&binding_frame;")}
        if(rt_value_kind(environment,RT_CLOSURE)||rt_value_kind(environment,RT_BORROWED_CLOSURE)){
          RTObject *closure=(RTObject *)environment;
          #{b.captures.values.each_with_index.map { |c, i| "#{@locations.fetch(c[:slot])}=closure->as.cells.items[#{i+2}];" }.join}
          (void)closure;
        }
        #{@compact ? @compact.initial : (b.cell_mask.zero? ? '' : roots(@live[0]))}
        #{b.slots.times.filter_map { |i| "if(!state->error)#{@locations.fetch(i)}=rt_environment(state,RT_CELL,1,&#{@locations.fetch(i)});" if b.cell_mask[i] == 1 }.join}
        state->depth++;state->generic_calls++;
        struct {int pc,pending_depth,local_depth;} handlers[#{b.handler_capacity}];
        struct {int error;const char *name;} pending[#{b.pending_capacity}];
        int local_depth=0,handler_count=0,pending_count=0,entry_cleanup_depth=state->cleanup_depth;
        RTValue result=RT_NIL;
      C
    end
    def body(text, ins)
      args = Array(ins[:arguments])
      text = text.gsub(/for\s*\(int i\s*=\s*0;\s*i\s*<\s*code->argc;\s*\+\+i\)\s*args\[i\]\s*=\s*slots\[code->arguments\[i\]\];/,
                       args.each_with_index.map { |slot, i| "args[#{i}]=#{@locations.fetch(slot)};" }.join)
      text = text.gsub('for (int i = 0; i < code->argc; ++i) captures[i + 2] = slots[code->arguments[i]];',
                       args.each_with_index.map { |slot, i| "captures[#{i+2}]=#{@locations.fetch(slot)};" }.join)
      if %w[RT_CALL_BORROW RT_SEND_BORROW].include?(ins[:op])
        addresses = @sites.fetch(ins[:a])[:captures].map { |slot| "&#{@locations.fetch(slot)}" }
        call = ins[:op] == 'RT_SEND_BORROW' ? "rt_borrowed_send(state,code,#{@locations.fetch(ins[:b])},addresses,args,block)" : 'rt_borrowed_call(state,code,addresses,args,block)'
        text = "{RTValue *addresses[]={#{addresses.empty? ? 'NULL' : addresses.join(',')}};" +
               args.each_with_index.map { |slot, i| "args[#{i}]=#{@locations.fetch(slot)};" }.join +
               "#{@locations.fetch(ins[:dst])}=#{call};break;}"
      end
      text.gsub!(/slots\[code->(dst|a|b)\]/) { @locations.fetch(ins.fetch(Regexp.last_match[1].to_sym, 0)) }
      raise Unsupported, "unplaced native slot in #{ins[:op]}" if text.include?('slots[')
      text
    end
    def report
      result = {layout: 'registers', addressable_bindings: @bindings.length, temporary_values: @bytecode.slots-@bindings.length,
       checkpoint_capacity: @root_capacity, checkpoints: @checkpoints.length, exceptional_edges: @exceptions.sum(&:length),
       checkpoint_value_copies: @checkpoints.sum { |pc| (@live[pc] - @bindings).length + 1 }}
      result.merge!(@compact.report.merge(unoptimized_checkpoint_value_copies: result[:checkpoint_value_copies])) if @compact
      result.merge!(binding_root_strategy: @binding_strategy,
                    persistent_binding_entries: @checkpoints.length * @bindings.length,
                    selected_binding_entries: @checkpoints.sum { |pc| @live_bindings ? (@bindings & @live[pc]).length : @bindings.length })
      result
    end
  end
end
