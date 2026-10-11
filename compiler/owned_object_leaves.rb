# frozen_string_literal: true
module Tumbler
  # Pure, bounded expression bodies only. Dispatch selects the CURRENT body
  # before this candidate runs; failed type/operator guards have no effects.
  class OwnedObjectLeaf
    class Ineligible < StandardError; end
    attr_reader :report
    def initialize(method, bytecode)
      @method, @bytecode, @lines, @mask, @nodes = method, bytecode, [], 0, 0
      @parameters = method[:parameters].each_with_index.to_h
      raise Ineligible unless bytecode.cell_mask.zero?
      @result = visit(method[:body])
      @report = {eligible: true, nodes: @nodes, core_mask: @mask, instructions: bytecode.code.length}
    rescue Ineligible
      @report = {eligible: false}
    end
    def visit(node)
      @nodes += 1
      raise Ineligible if @nodes > 32
      return visit(node[:body].first) if node[:op] == 'sequence' && node[:body].length == 1
      value = "t#{@nodes}"
      case node[:op]
      when 'ivar_read'
        @lines << "RTValue #{value}=receiver->as.cells.items[#{node[:id]}];"
      when 'read'
        raise Ineligible unless node.fetch(:depth, 0).zero? && @parameters.key?(node[:name])
        @lines << "RTValue #{value}=arguments[#{@parameters.fetch(node[:name])}];"
      when 'self' then @lines << "RTValue #{value}=state->receiver;"
      when 'integer' then @lines << "RTValue #{value}=rt_box(INT64_C(#{node[:value]}));"
      when 'nil' then @lines << "RTValue #{value}=RT_NIL;"
      when 'boolean' then @lines << "RTValue #{value}=#{node[:value] ? 'RT_TRUE' : 'RT_FALSE'};"
      when 'ruby_send'
        operators = %w[+ - * < <= > >= ==]
        op = operators.index(node[:name])
        raise Ineligible unless op && node[:dispatch] == 'explicit' && node[:arguments].length == 1 && !node[:block] && node[:keywords].empty? && !node[:context]
        left, right = visit(node[:receiver]), visit(node[:arguments].first)
        @mask |= 1 << op
        @lines << "if(!rt_small(#{left}) || !rt_small(#{right}))return 0;"
        if op < 3
          operation = %w[add sub mul][op]
          @lines << "int64_t n#{value};if(__builtin_#{operation}_overflow(rt_unbox(#{left}),rt_unbox(#{right}),&n#{value}) || n#{value}<RT_MIN_INT || n#{value}>RT_MAX_INT)return 0;"
          @lines << "RTValue #{value}=rt_box(n#{value});"
        else
          @lines << "RTValue #{value}=rt_unbox(#{left})#{node[:name]}rt_unbox(#{right})?RT_TRUE:RT_FALSE;"
        end
      else raise Ineligible
      end
      value
    end
    def c(index)
      return nil unless @report[:eligible]
      <<~C
        static int owned_object_leaf_#{index}(RTState *state,RTValue *arguments,RTValue *result){
          (void)arguments;
          if(!rt_value_kind(state->receiver,RT_INSTANCE))return 0;
          RTObject *receiver=(RTObject *)state->receiver;(void)receiver;
          if(state->changed_core & #{@mask})return 0;
          #{@lines.join("\n")}
          if(!rt_object_leaf_steps(state,#{@bytecode.code.length},object_leaf_code_#{index}))return -1;
          *result=#{@result};return 1;
        }
      C
    end
  end
end
