# frozen_string_literal: true

module Tumbler
  # Inline bounded same-receiver calls only under entry-identity guards. Every
  # original construction remains in the graph; equal pure facts can be shared.
  class CallFusion < ScalarStrings
    MAX_CALLS = 16
    MAX_DEPTH = 8
    MAX_MATERIALIZATIONS = 64
    Aggregate = Struct.new(:id, :values, keyword_init: true)
    Mapping = Struct.new(:id, :pairs, keyword_init: true)
    Decimal = Struct.new(:id, :scalar, keyword_init: true)

    def initialize(method, index, methods)
      @definitions = methods.each_with_index.to_h { |definition, number| [definition[:name], [definition, number]] }
      @dependencies, @calls, @stack, @length_scalars = {}, [], [method[:name]], {}
      @materialization_serial = 0
      @uses_decimal = false
      super(method, index)
      @parts = nil if @calls.empty? || ENV['TUMBLER_DISABLE_CALL_FUSION'] == '1'
    end

    def accepted_result?
      @result.is_a?(Scalar) || @result.is_a?(Aggregate) || @result.is_a?(Mapping)
    end

    def materialization_id
      raise Ineligible if @materialization_serial >= MAX_MATERIALIZATIONS
      @materialization_serial += 1
      "object#{@materialization_serial}"
    end

    def children(value)
      return value.values if value.is_a?(Aggregate)
      return value.pairs.flatten(1) if value.is_a?(Mapping)
      []
    end

    def plans_in(value, seen = {})
      return [] if !value.respond_to?(:id) || seen[value.id]
      seen[value.id] = true
      value.is_a?(Plan) ? [value] : children(value).flat_map { |child| plans_in(child, seen) }
    end

    def pooled_literal?(plan)
      plan.is_a?(Plan) && !plan.fresh && plan.id.start_with?('literal')
    end

    def extra_pieces
      plans_in(@result).reject { |plan| pooled_literal?(plan) }.flat_map(&:pieces)
    end

    def remap_result(remap)
      mapped = {}
      visit = lambda do |value|
        next mapped[value.id] if mapped.key?(value.id)
        mapped[value.id] = case value
        when Plan
          Plan.new(id: value.id, fresh: value.fresh, pieces: pooled_literal?(value) ? [] : value.pieces.map { |piece| remap.fetch(piece) }.freeze)
        when Aggregate then Aggregate.new(id: value.id, values: value.values.map { |child| visit.call(child) })
        when Mapping then Mapping.new(id: value.id, pairs: value.pairs.map { |pair| pair.map { |child| visit.call(child) } })
        else value
        end
      end
      @result = visit.call(@result)
    end

    def scalar(type, op, data, line)
      return super unless op == 'length'
      key = @queries.fetch(data[:query])[:pieces]
      @length_scalars[key] ||= super
    end

    def value(node)
      case node[:op]
      when 'call'
        raise Ineligible if @branch_depth.to_i > 0
        name = node[:name]
        definition, index = @definitions.fetch(name) { raise Ineligible }
        raise Ineligible if @stack.include?(name) || @stack.length >= MAX_DEPTH || @calls.length >= MAX_CALLS
        raise Ineligible unless node[:arguments].length == definition[:parameters].length
        arguments = node[:arguments].map { |argument| value(argument) }
        raise Ineligible if @calls.length >= MAX_CALLS
        raise Ineligible unless arguments.all? { |argument| argument.is_a?(Plan) || argument.is_a?(Scalar) }
        @steps.concat(arguments.grep(Scalar))
        @dependencies[index] = name
        @calls << { name: name, method_index: index, line: node[:line] }
        caller_environment, caller_versions = @environment, @versions
        @environment = definition[:parameters].zip(arguments).to_h
        @versions = definition[:parameters].to_h { |parameter| [parameter, 0] }
        @stack << name
        begin
          body = definition[:body]
          raise Ineligible unless body[:op] == 'sequence' && (1..MAX_STATEMENTS).cover?(body[:body].length)
          result = nil
          body[:body].each { |statement| result = statement_value(statement) }
          raise Ineligible unless result.is_a?(Plan) || result.is_a?(Scalar)
          result
        ensure
          @stack.pop
          @environment, @versions = caller_environment, caller_versions
        end
      when 'array'
        values = node[:values].map { |child| value(child) }
        @steps.concat(values.grep(Scalar))
        Aggregate.new(id: materialization_id, values: values)
      when 'hash'
        pairs = node[:pairs].map { |key, child| [value(key), value(child)] }
        # Literal frozen String keys cannot invoke user hash/eql? callbacks.
        raise Ineligible unless pairs.all? { |key, _| key.is_a?(Plan) && key.id.start_with?('literal') && !key.fresh }
        @steps.concat(pairs.flatten(1).grep(Scalar))
        Mapping.new(id: materialization_id, pairs: pairs)
      when 'to_s'
        operand = integer(value(node[:receiver]), node[:line])
        @steps << operand
        @uses_decimal = true
        Decimal.new(id: materialization_id, scalar: operand)
      when 'if'
        @branch_depth = @branch_depth.to_i + 1
        begin
          super
        ensure
          @branch_depth -= 1
        end
      else
        super
      end
    end

    def guard_checks
      @constructions.uniq { |node| [node[:reserve], node[:pieces]] }
    end

    def report
      return nil unless eligible?
      super.merge(calls: @calls, method_dependencies: @dependencies.values,
                  original_queries: @queries.length, distinct_lengths: @length_scalars.length,
                  distinct_construction_checks: guard_checks.length,
                  return_value: @result.is_a?(Scalar) ? "s#{@result.id}" : @result.id,
                  result_type: @result.is_a?(Aggregate) ? :array : @result.is_a?(Mapping) ? :hash : @result.type,
                  uses_decimal: @uses_decimal)
    end

    def boxed_scalar(node)
      name = "scalar_#{node.id}"
      { integer: "LONG2FIX(#{name})", boolean: "(#{name} ? Qtrue : Qfalse)", nil: 'Qnil' }.fetch(node.type)
    end

    def definition
      return '' unless eligible?
      @lines, @emitted = [], []
      @steps.each { |node| emit_scalar(node.id) }
      # Materialization is a separate phase: no bailout or semantic dispatch can
      # restart the source after the first returned object has been allocated.
      output, names, objects = [], {}, []
      materialize = lambda do |value|
        if value.is_a?(Scalar)
          emit_scalar(value.id)
          next boxed_scalar(value)
        end
        next names[value.id] if names.key?(value.id)
        name = "returned_#{objects.length}"
        names[value.id] = name
        objects << name
        case value
        when Plan
          if value.fresh
            output << "static const unsigned char pieces_#{name}[] = {#{value.pieces.join(', ')}};"
            output << "#{name} = tumbler_materialize_checked(#{value.pieces.length}, pieces_#{name}, pinned, lengths, ranges, encoding);"
          elsif pooled_literal?(value)
            output << "#{name} = literal_values[#{value.id.delete_prefix('literal')}];"
          else
            output << "#{name} = pinned[#{value.pieces.first}];"
          end
        when Decimal
          emit_scalar(value.scalar.id)
          output << "#{name} = rb_fix2str(#{boxed_scalar(value.scalar)}, 10);"
        when Aggregate
          elements = value.values.map { |child| materialize.call(child) }
          output << "VALUE elements_#{name}[#{[elements.length, 1].max}] = {#{elements.empty? ? 'Qnil' : elements.join(', ')}};"
          output << "#{name} = rb_ary_new_from_values(#{elements.length}, elements_#{name});"
        when Mapping
          pairs = value.pairs.map { |key, child| [materialize.call(key), materialize.call(child)] }
          output << "#{name} = rb_hash_new();"
          pairs.each { |key, child| output << "rb_hash_aset(#{name}, #{key}, #{child});" }
        else raise Ineligible
        end
        name
      end
      result = materialize.call(@result)
      plans = plans_in(@result).reject { |plan| pooled_literal?(plan) }
      checks = guard_checks.map { |node| "{#{node[:pieces].length}, #{node[:reserve]}, {#{node[:pieces].join(', ')}}}" }.join(",\n")
      <<~C
        static VALUE tumbler_fused_#{@index}(VALUE self, VALUE *argv) {
          if (self != tumbler_call_owner) return Qundef;
          #{@dependencies.keys.map { |number| "if (!tumbler_same_method(self, #{number})) return Qundef;" }.join("\n")}
          #{@integer_inputs.keys.map { |argument| "if (!RB_FIXNUM_P(argv[#{argument}])) return Qundef;" }.join("\n")}
          if (!tumbler_fast_eligible(0, NULL, #{@integer_mask})) return Qundef;
          #{@uses_decimal ? 'if (!tumbler_builtin_decimal()) return Qundef;' : ''}
          VALUE atoms[] = {#{@atoms.join(', ')}};
          static const struct tumbler_string_check checks[] = {#{checks}};
          static const int literals[] = {#{literal_indices.join(', ')}};
          long lengths[#{@atoms.length}];
          int ranges[#{@atoms.length}];
          rb_encoding *encoding;
          if (!tumbler_check_strings(#{@atoms.length}, atoms, #{guard_checks.length}, checks,
              literals, #{@uses_plus ? 1 : 0}, 1, lengths, ranges, &encoding)) return Qundef;
          #{@nodes.map { |node| "long scalar_#{node.id};" }.join("\n")}
          #{@lines.join("\n")}
          #{plans.empty? ? '' : "volatile VALUE pinned[#{@atoms.length}];\nfor (int i = 0; i < #{@atoms.length}; ++i) pinned[i] = atoms[i];"}
          #{objects.map { |name| "volatile VALUE #{name} = Qnil;" }.join("\n")}
          #{output.join("\n")}
          #{objects.map { |name| "RB_GC_GUARD(#{name});" }.join("\n")}
          #{plans.empty? ? '' : "for (int i = 0; i < #{@atoms.length}; ++i) RB_GC_GUARD(pinned[i]);"}
          return #{result};
        }
      C
    end

    def entry
      return '' unless eligible?
      <<~C
        VALUE fused_result = tumbler_fused_#{@index}(self, argv);
        if (fused_result != Qundef) return fused_result;
      C
    end
  end
end
