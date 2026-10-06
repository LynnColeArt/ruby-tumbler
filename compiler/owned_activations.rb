# frozen_string_literal: true
require_relative 'owned_registers'

module Tumbler
  # Specialize the existing instruction implementation into static C labels.
  # Runtime operation bodies and frame setup are shared with the VM. There is
  # no inferred effect reordering and no fallback once an activation has begun.
  class OwnedActivation
    attr_reader :report
    def initialize(registers: false, borrow_sites: [], compact: false, live_bindings: false)
      @registers, @borrow_sites = registers, borrow_sites
      @compact = compact
      @live_bindings = live_bindings
      source = File.read(File.join(__dir__, '..', 'runtime', 'owned_runtime.c'))
      @prologue = source.split('/* activation prologue */', 2).last.split('/* activation steps */', 2).first
      @epilogue = source.split('/* activation epilogue */', 2).last.split("\n}", 2).first
      steps = source.split('switch (code->op) {', 2).last.split("        default:", 2).first
      labels = steps.to_enum(:scan, /^        case (RT_\w+):/).map { [Regexp.last_match[1], Regexp.last_match.begin(0), Regexp.last_match.end(0)] }
      @bodies = {}
      shared = nil
      labels.each_with_index.to_a.reverse_each do |(name, _, finish), i|
        body = steps[finish...(labels[i+1] ? labels[i+1][1] : steps.length)].strip
        shared = body unless body.empty?
        @bodies[name] = shared
      end
      @report = []
    end

    def c(bytecode, symbol)
      unknown = bytecode.code.map { |i| i[:op] }.uniq - @bodies.keys
      unless unknown.empty?
        @report << {symbol: symbol, compiled: false, reason: "unlowered instructions #{unknown.join(',')}"}
        return nil
      end
      count = bytecode.code.length
      placement = nil
      placement_fallback = nil
      if @registers
        begin
          placement = OwnedRegisters.new(bytecode, @borrow_sites, compact: @compact, live_bindings: @live_bindings)
        rescue Unsupported => error
          placement_fallback = error.message
        end
      end
      instructions = bytecode.code.each_with_index.map do |instruction, i|
        op = instruction[:op]
        target = "op_#{instruction[:id]}"
        body = @bodies.fetch(op).dup
        body = placement.body(body, instruction) if placement
        # These jumps have no new side effect after their entry safepoint.
        body.gsub!('pc = code->id; continue;', "goto #{target};")
        if %w[RT_JUMP RT_BRANCH RT_RESCUE RT_EACH_NEXT].include?(op)
          body.gsub!('pc = code->id;', "goto #{target};")
          body.gsub!('pc=code->id;', "goto #{target};")
        end
        body.gsub!('pc = definition->count;', 'goto done;')
        allowed = %w[RT_RESCUE RT_PROPAGATE RT_ENSURE_ENTER].include?(op)
        entry_error = allowed ? '' : 'if(state->error)goto done;'
        tick_error = allowed ? '' : 'if(state->error)goto unwind;'
        literal = '{' + instruction.map { |key, value| ".#{key}=#{value.is_a?(Array) ? '{'+value.join(',')+'}' : value}" }.join(',') + '}'
        <<~C
          op_#{i}: {
              #{entry_error}
              if(!state->cleanup_depth && rt_cancelled && !state->error)rt_fail(state,8,NULL);
              if(++state->operation_steps>UINT64_C(100000000) && !state->error)rt_fail(state,4,NULL);
              #{tick_error}
              state->instructions++;
              #ifdef TUMBLER_PROFILE
              state->opcode_counts[#{op}]++;
              #endif
              static const RTInstruction instruction=#{literal};
              const RTInstruction *code=&instruction;
              (void)code;
              #{placement ? placement.checkpoint(i) : ''}
              do { #{body} } while(0);
              if(state->error)goto unwind;
              goto op_#{i+1};
          }
        C
      end
      targets = bytecode.code.select { |i| i[:op] == 'RT_PROTECT' }.map { |i| i[:id] }.uniq
      @report << {symbol: symbol, compiled: true, instructions: count, slots: bytecode.slots, handlers: targets.length,
                  placement: placement ? placement.report : {layout: 'slots', fallback: placement_fallback}}
      result = <<~C
        static RTValue #{symbol}(RTState *state, const RTDefinition *definition, RTValue *parameters, RTValue environment, RTValue block) {
          (void)definition;
          static const int capture_slots[] = {#{bytecode.captures.empty? ? '0' : bytecode.captures.values.map { |c| c[:slot] }.join(',')}};
          (void)capture_slots;
          #{placement ? placement.prologue : @prologue}
          state->native_activations++;
          RTValue args[16]; (void)args; (void)pending;
          goto op_0;
          #{instructions.join("\n")}
          op_#{count}: goto done;
          unwind:
              if(!handler_count)goto done;
              --handler_count;
              state->depth-=local_depth-handlers[handler_count].local_depth;
              local_depth=handlers[handler_count].local_depth;
              pending_count=handlers[handler_count].pending_depth;
              state->cleanup_depth=entry_cleanup_depth+pending_count;
              switch(handlers[handler_count].pc) {
              #{targets.map { |pc| "case #{pc}: goto op_#{pc};" }.join("\n")}
              default: rt_fail(state,4,NULL); goto done;
              }
          done:
          #{@epilogue}
        }
      C
      {slots: bytecode.slots, parameters: bytecode.parameter_count,
       cell_mask: "UINT64_C(#{bytecode.cell_mask})", capture_count: bytecode.captures.length,
       handler_capacity: bytecode.handler_capacity, pending_capacity: bytecode.pending_capacity}.each do |key, value|
        result.gsub!("definition->#{key}", value.to_s)
      end
      result.gsub!('definition->capture_slots[i]', 'capture_slots[i]')
      result
    end
  end
end
