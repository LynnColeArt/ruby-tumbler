# frozen_string_literal: true

module Tumbler
  # Candidate signatures are propagated through a bounded, pure call graph.
  # Entry guards prove the candidate; an unboxed failure propagates to the root
  # before restarting the original dynamically dispatched body.
  class TypedCalls
    MAX_VARIANTS = 16
    MAX_CALLS = 32
    MAX_DEPTH = 8
    MAX_NODES = 512
    WORK_BUDGET = 2048

    class Region < IntegerFastPath
      attr_reader :symbol, :signature

      def initialize(method, index, owner, signature, symbol)
        @owner, @signature, @symbol = owner, signature, symbol
        super(method, index, parameter_types: signature)
      end

      def analyze(node, environment)
        @owner.observe
        return super unless node[:op] == 'call'
        signature = node[:arguments].map { |argument| analyze(argument, environment) }
        callee = @owner.resolve(node[:name], signature)
        node[:typed_symbol] = callee.symbol
        node[:native_type] = callee.result_type
        @owner.record(@symbol, callee, node[:name])
        node[:native_type]
      end

      def find_branches(value)
        if value.is_a?(Hash) && value[:op] == 'call'
          @call_slots[value.object_id] = { arguments: temp, result: temp, count: value[:arguments].length }
        end
        super
      end

      def expression(node)
        return super unless node[:op] == 'call'
        # Capture all arguments left-to-right before storing or calling. Later
        # local assignments must not change earlier argument values.
        values = node[:arguments].map { |argument| expression(argument) }
        slots = @call_slots.fetch(node.object_id)
        values.each_with_index do |value, index|
          pointer = temp
          emit "#{pointer} = getelementptr i64, ptr #{slots[:arguments]}, i64 #{index}"
          store(pointer, value)
        end
        remaining, available = load('%budget'), temp
        emit "#{available} = icmp sgt i64 #{remaining}, 0"
        guard(available)
        next_remaining = temp
        emit "#{next_remaining} = sub i64 #{remaining}, 1"
        store('%budget', next_remaining)
        status, succeeded = temp, temp
        emit "#{status} = call i32 @#{node[:typed_symbol]}(ptr #{slots[:arguments]}, ptr #{slots[:result]}, ptr %budget)"
        emit "#{succeeded} = icmp ne i32 #{status}, 0"
        guard(succeeded)
        load(slots[:result])
      end

      def compile
        @call_slots = {}
        prepare_locals(shared_budget: true)
        @call_slots.each_value do |slots|
          emit "#{slots[:arguments]} = alloca [#{[slots[:count], 1].max} x i64], align 8"
          emit "#{slots[:result]} = alloca i64, align 8"
        end
        store('%result', expression(@method[:body]))
        emit 'ret i32 1'
        block('bailout')
        emit 'ret i32 0'
        attribute = ENV['TUMBLER_TYPED_NOINLINE'] == '1' && !@symbol.end_with?('_root') ? ' noinline' : ''
        linkage = @symbol.end_with?('_root') ? 'hidden' : 'internal'
        "define #{linkage} i32 @#{@symbol}(ptr %arguments, ptr %result, ptr %budget)#{attribute} {\n#{@lines.join("\n")}\n}\n"
      end
    end

    def initialize(method, index, methods)
      @index = index
      @definitions = methods.each_with_index.to_h { |definition, number| [definition[:name], [definition, number]] }
      @variants, @dependencies, @calls = {}, {}, []
      @active, @nodes, @serial = [index], 0, 0
      @root = Region.new(method, index, self, Array.new(method[:parameters].length, :integer), "tumbler_typed_#{index}_root")
      @eligible = @root.eligible? && !@calls.empty? && ENV['TUMBLER_DISABLE_TYPED_CALLS'] != '1'
    end

    def observe
      @nodes += 1
      raise IntegerFastPath::Ineligible if @nodes > MAX_NODES
    end

    def resolve(name, signature)
      definition, index = @definitions.fetch(name) { raise IntegerFastPath::Ineligible }
      raise IntegerFastPath::Ineligible unless signature.length == definition[:parameters].length
      raise IntegerFastPath::Ineligible if @active.include?(index) || @active.length >= MAX_DEPTH
      @dependencies[index] = name
      key = [index, signature]
      return @variants[key] if @variants.key?(key)
      raise IntegerFastPath::Ineligible if @serial >= MAX_VARIANTS
      @serial += 1
      symbol = "tumbler_typed_#{@index}_variant#{@serial}"
      @active << index
      begin
        region = Region.new(definition, index, self, signature, symbol)
        raise IntegerFastPath::Ineligible unless region.eligible?
        @variants[key] = region
      ensure
        @active.pop
      end
    end

    def record(caller, callee, name)
      raise IntegerFastPath::Ineligible if @calls.length >= MAX_CALLS
      @calls << { caller: caller, callee: callee.symbol, name: name,
                  parameter_types: callee.signature, result_type: callee.result_type }
    end

    def eligible?
      @eligible
    end

    def mask
      ([@root] + @variants.values).reduce(0) { |bits, region| bits | region.mask }
    end

    def compile
      return '' unless eligible?
      (@variants.values + [@root]).map(&:compile).join("\n")
    end

    def report
      return nil unless eligible?
      { name: @definitions.values.find { |_, index| index == @index }.first[:name],
        parameter_types: @root.signature, result_type: @root.result_type,
        variants: @variants.values.map { |region| { symbol: region.symbol, parameter_types: region.signature, result_type: region.result_type } },
        calls: @calls, method_dependencies: @dependencies.values, integer_mask: mask,
        analysis_nodes: @nodes, shared_work_budget: WORK_BUDGET, budget_charges: %w[loop_condition call],
        inline_disabled: ENV['TUMBLER_TYPED_NOINLINE'] == '1', protocol: 'unboxed i64 arguments/result plus success status and shared budget' }
    end

    def declaration
      eligible? ? "extern int #{@root.symbol}(long *arguments, long *result, long *budget);" : ''
    end

    def entry(argc: 'argc', argv: 'argv', receiver_guard: 'self == tumbler_call_owner', method_guard: 'tumbler_same_method', success: '')
      return '' unless eligible?
      kind = { integer: 0, nil: 1, boolean: 2 }.fetch(@root.result_type)
      <<~C
        if (#{receiver_guard} && tumbler_fast_eligible(#{argc}, #{argv}, #{mask}) &&
            #{@dependencies.keys.map { |number| "#{method_guard}(self, #{number})" }.join(' && ')}) {
          long arguments[#{[@root.signature.length, 1].max}], result, budget = #{WORK_BUDGET};
          for (int i = 0; i < #{argc}; ++i) arguments[i] = FIX2LONG(#{argv}[i]);
          if (#{@root.symbol}(arguments, &result, &budget)) { #{success} return tumbler_immediate(result, #{kind}); }
        }
      C
    end
  end
end
