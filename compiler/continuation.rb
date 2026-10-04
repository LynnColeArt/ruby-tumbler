# frozen_string_literal: true
require 'set'

module Tumbler
  # One trailing guarded region in a class method. The generic prefix commits its
  # effects into the existing rooted frame; speculative local writes stay in
  # private scalar storage. Failure starts the generic suffix at that checkpoint.
  class Continuation
    MAX_CUTS = 32
    MAX_INPUTS = 16
    attr_reader :start, :index, :inputs, :integer, :typed, :strings, :materialized

    def initialize(method, owner_index, methods)
      @method, @index = method, methods.length + owner_index
      @eligible = false
      body = method[:body]
      return unless body[:op] == 'sequence' && body[:body].length > 1
      statements = body[:body]
      ([1, statements.length - MAX_CUTS].max...statements.length).each do |start|
        tail = {op: 'sequence', body: statements.drop(start), line: statements[start][:line]}
        @inputs = []
        collect_inputs(tail, Set.new)
        next if @inputs.length > MAX_INPUTS || !computation?(tail)
        region = method.merge(name: "$continuation_#{owner_index}", parameters: @inputs, body: tail)
        integer = IntegerFastPath.new(region, @index)
        typed = TypedCalls.new(region, @index, methods)
        strings = ScalarStrings.new(region, @index)
        materialized = DeferredStrings.new(region)
        materialized = nil unless materialized.eligible? && %w[string append].include?(materialized.report[:consumer]) &&
                                  ENV['TUMBLER_DISABLE_STRING_MATERIALIZATION'] != '1'
        next unless integer.eligible? || typed.eligible? || strings.eligible? || materialized
        @start, @integer, @typed, @strings = start, integer, typed, strings
        @materialized = materialized
        @eligible = true
        break
      end
    end

    def eligible? = @eligible

    def computation?(node)
      case node
      when Hash then %w[send call while bytesize interpolate].include?(node[:op]) || node.values.any? { |value| computation?(value) }
      when Array then node.any? { |value| computation?(value) }
      else false
      end
    end

    # Reads before definite assignment are the checkpoint's live scalar inputs.
    # A loop body may not run, and only assignments in both branches dominate a
    # later read. Extra conservative inputs simply make a guard fail safely.
    def collect_inputs(node, defined)
      case node[:op]
      when 'read'
        @inputs << node[:name] unless defined.include?(node[:name]) || @inputs.include?(node[:name])
      when 'write'
        collect_inputs(node[:value], defined)
        defined.add(node[:name])
      when 'sequence'
        node[:body].each { |child| collect_inputs(child, defined) }
      when 'if'
        collect_inputs(node[:condition], defined)
        yes, no = defined.dup, defined.dup
        collect_inputs(node[:then], yes)
        collect_inputs(node[:else], no)
        defined.replace(yes & no)
      when 'while'
        collect_inputs(node[:condition], defined)
        collect_inputs(node[:body], defined.dup)
      else
        node.each_value do |value|
          collect_children(value, defined)
        end
      end
    end

    def collect_children(value, defined)
      case value
      when Hash then value[:op] ? collect_inputs(value, defined) : value.each_value { |child| collect_children(child, defined) }
      when Array then value.each { |child| collect_children(child, defined) }
      end
    end

    def compile = @integer.compile + @typed.compile

    def declaration = "declare i64 @class_region_#{@index}(i64, ptr)\n"

    def definition
      positions = @inputs.map { |name| @method[:locals].index(name) }
      raise Unsupported, 'continuation input is not a rooted local' if positions.any?(&:nil?)
      typed_entry = @typed.entry(argc: @inputs.length.to_s, argv: 'values', receiver_guard: 'class_capture_enabled',
        method_guard: 'class_same_method', success: 'class_continuation_typed++;')
      integer_entry = if @integer.eligible?
        <<~C
          if (tumbler_fast_eligible(#{@inputs.length}, values, #{@integer.mask})) {
            long arguments[#{[@inputs.length, 1].max}];
            for (int i = 0; i < #{@inputs.length}; ++i) arguments[i] = FIX2LONG(values[i]);
            VALUE result;
            if (tumbler_fast_body_#{@index}(arguments, &result)) { class_continuation_integer++; return result; }
          }
        C
      else ''
      end
      string_entry = if @strings.eligible?
        <<~C
          VALUE string_result = tumbler_scalar_#{@index}(values);
          if (string_result != Qundef) { class_continuation_strings++; return string_result; }
        C
      else ''
      end
      <<~C
        #{@strings.definition}
        #{@typed.declaration}
        #{@integer.eligible? ? "extern int tumbler_fast_body_#{@index}(long *, VALUE *);" : ''}
        VALUE class_region_#{@index}(VALUE self, VALUE *slots) {
          class_continuation_attempts++;
          VALUE values[#{[@inputs.length, 1].max}];
          #{positions.each_with_index.map { |position, i| "values[#{i}] = slots[#{position}];" }.join("\n")}
          #{typed_entry}
          #{integer_entry}
          #{string_entry}
          #{@materialized&.entry(argv: 'values', success: @materialized.report[:consumer] == 'append' ? 'class_continuation_appended++;' : 'class_continuation_materialized++;')}
          class_continuation_fallbacks++;
          return Qundef;
        }
      C
    end

    def success_description
      if @materialized&.report&.fetch(:consumer) == 'append'
        'append virtual pieces to the existing String; commit begins at capacity preparation; no restart afterward'
      elsif @materialized
        'return one fresh String; inputs remain rooted through allocation; no later suffix-local observers'
      else
        'return an immediate result; no subsequent code observes suffix locals'
      end
    end

    def report
      {name: @method[:name], symbol_index: @index, prefix_statements: @start,
       suffix_line: @method[:body][:body][@start][:line], live_inputs: @inputs,
       checkpoint: 'rooted boxed locals after prefix; String metadata rechecked here; speculative writes do not modify locals',
       failure: 'execute only the generic suffix in the same native frame',
       success: success_description,
       integer: @integer.eligible?, typed_calls: @typed.report, scalar_strings: @strings.report,
       materialized_string: @materialized&.report,
       bounds: {candidate_cuts: MAX_CUTS, live_inputs: MAX_INPUTS}}
    end
  end
end
