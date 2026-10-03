# frozen_string_literal: true

module Tumbler
  # Pure scalar consumers of virtual Strings. A checked primitive bailout can
  # restart the original body: no allocation, callback, or safepoint has run.
  class ScalarStrings < DeferredStrings
    MAX_SCALARS = 128
    MAX_BRANCHES = 16
    Scalar = Struct.new(:id, :type, :op, :data, :line, keyword_init: true)

    def initialize(method, index)
      @method, @index = method, index
      @kind = "scalar"
      @atoms, @atom_indices, @constructions, @bindings = [], {}, [], []
      @environment, @versions = {}, {}
      @uses_plus, @serial, @integer_mask, @branches = false, 0, 0, 0
      @nodes, @queries, @steps, @integer_inputs = [], [], [], {}
      body = method[:body]
      return unless body[:op] == "sequence" && (1..MAX_STATEMENTS).cover?(body[:body].length)
      begin
        method[:parameters].each_with_index do |name, argument|
          @environment[name] = Plan.new(id: "arg#{argument}", pieces: [atom("argv[#{argument}]")], fresh: false)
          @versions[name] = 0
        end
        body[:body].each { |node| @result = statement_value(node) }
        return unless accepted_result? && !@queries.empty? && !@constructions.empty?
        remap = prune_atom_table(@queries.flat_map { |query| query[:pieces] } + extra_pieces)
        @queries.each { |query| query[:pieces] = query[:pieces].map { |atom| remap.fetch(atom) }.freeze }
        remap_result(remap)
        @parts = @queries.flat_map { |query| query[:pieces] }.uniq.freeze
      rescue Ineligible
        @parts = nil
      end
    end

    def accepted_result?
      @result.is_a?(Scalar)
    end

    def extra_pieces
      []
    end

    def remap_result(remap)
    end

    def statement_value(node)
      result = value(node[:op] == 'write' ? node[:value] : node)
      if node[:op] == 'write'
        name = node[:name]
        @environment[name] = result
        @versions[name] = @versions.fetch(name, -1) + 1
        identifier = result.is_a?(Scalar) ? "s#{result.id}" : result.respond_to?(:id) ? result.id : 'aggregate'
        @bindings << { name: name, version: @versions[name], value: identifier, line: node[:line] }
      end
      # Even dead scalar operations retain their guards/overflow checkpoints.
      @steps << result if result.is_a?(Scalar)
      result
    end

    def scalar(type, op, data, line)
      raise Ineligible if @nodes.length == MAX_SCALARS
      result = Scalar.new(id: @nodes.length, type: type, op: op, data: data, line: line)
      @nodes << result
      result
    end

    def integer(value, line)
      return value if value.is_a?(Scalar) && value.type == :integer
      if value.is_a?(Plan) && (match = /\Aarg(\d+)\z/.match(value.id))
        index = match[1].to_i
        return @integer_inputs[index] ||= scalar(:integer, "argument", { index: index }, line)
      end
      raise Ineligible
    end

    def combine(plans)
      raise Ineligible unless plans.all? { |plan| plan.is_a?(Plan) }
      super
    end

    def value(node)
      case node[:op]
      when "integer"
        scalar(:integer, "literal", { value: node[:value] }, node[:line])
      when "boolean"
        scalar(:boolean, "literal", { value: node[:value] ? 1 : 0 }, node[:line])
      when "nil"
        scalar(:nil, "literal", { value: 0 }, node[:line])
      when "stringify"
        result = value(node[:value])
        raise Ineligible unless result.is_a?(Plan)
        result
      when "bytesize"
        receiver = value(node[:receiver])
        raise Ineligible unless receiver.is_a?(Plan)
        query = @queries.length
        @queries << { receiver: receiver.id, pieces: receiver.pieces, line: node[:line] }
        scalar(:integer, "length", { query: query }, node[:line])
      when "send"
        left, right = value(node[:receiver]), value(node[:argument])
        if left.is_a?(Plan) && right.is_a?(Plan) && node[:operator] == "+"
          @uses_plus = true
          construct("plus", combine([left, right]), node[:line])
        else
          left, right = integer(left, node[:line]), integer(right, node[:line])
          code = Frontend::OPERATORS.index(node[:operator].to_sym)
          raise Ineligible unless code
          @integer_mask |= 1 << code
          scalar(code < 3 ? :integer : :boolean, "operator",
                 { operator: node[:operator], left: left.id, right: right.id }, node[:line])
        end
      when "if"
        @branches += 1
        raise Ineligible if @branches > MAX_BRANCHES
        condition = value(node[:condition])
        if condition.is_a?(Plan)
          if (match = /\Aarg(\d+)\z/.match(condition.id))
            condition = scalar(:boolean, "truthy_argument", { index: match[1].to_i }, node[:line])
          else
            condition = scalar(:boolean, "literal", { value: 1 }, node[:line])
          end
        end
        raise Ineligible unless condition.is_a?(Scalar)
        count = @constructions.length
        yes, no = value(node[:then]), value(node[:else])
        # String construction or assignments in an arm need path-specific state.
        raise Ineligible unless @constructions.length == count && yes.is_a?(Scalar) &&
                                no.is_a?(Scalar) && yes.type == no.type
        scalar(yes.type, "if", { condition: condition.id, yes: yes.id, no: no.id }, node[:line])
      else
        super
      end
    end

    def report
      return nil unless eligible?
      { name: @method[:name], consumer: "scalar", atoms: @atoms, bindings: @bindings,
        constructions: @constructions, queries: @queries, integer_mask: @integer_mask,
        integer_arguments: @integer_inputs.keys, return_value: @result.is_a?(Scalar) ? "s#{@result.id}" : 'aggregate',
        result_type: @result.is_a?(Scalar) ? @result.type : :array, steps: @steps.map(&:id),
        scalars: @nodes.map { |node| { id: node.id, type: node.type, op: node.op, **node.data, line: node.line } } }
    end

    def emit(line)
      @lines << line
    end

    def emit_scalar(id)
      name = "scalar_#{id}"
      return name if @emitted.include?(id)
      node = @nodes.fetch(id)
      data = node.data
      case node.op
      when "literal"
        emit "#{name} = #{data[:value]}L;"
      when "argument"
        emit "#{name} = FIX2LONG(argv[#{data[:index]}]);"
      when "truthy_argument"
        emit "#{name} = RTEST(argv[#{data[:index]}]);"
      when "length"
        emit "#{name} = 0;"
        @queries.fetch(data[:query])[:pieces].each do |atom|
          emit "if (lengths[#{atom}] > LONG_MAX - #{name}) return Qundef;"
          emit "#{name} += lengths[#{atom}];"
        end
        emit "if (#{name} > 4611686018427387903L) return Qundef;"
      when "operator"
        left, right = emit_scalar(data[:left]), emit_scalar(data[:right])
        intrinsic = { "+" => "add", "-" => "sub", "*" => "mul" }[data[:operator]]
        if intrinsic
          emit "if (__builtin_#{intrinsic}_overflow(#{left}, #{right}, &#{name})) return Qundef;"
          emit "if (#{name} < -4611686018427387904L || #{name} > 4611686018427387903L) return Qundef;"
        else
          emit "#{name} = #{left} #{data[:operator]} #{right};"
        end
      when "if"
        condition = emit_scalar(data[:condition])
        type = @nodes.fetch(data[:condition]).type
        truth = type == :integer ? "1" : type == :nil ? "0" : "#{condition} != 0"
        before = @emitted.dup
        emit "if (#{truth}) {"
        yes = emit_scalar(data[:yes])
        emit "#{name} = #{yes};"
        yes_emitted = @emitted.dup
        @emitted = before.dup
        emit "} else {"
        no = emit_scalar(data[:no])
        emit "#{name} = #{no};"
        emit "}"
        @emitted &= yes_emitted
      end
      @emitted << id
      name
    end

    def definition
      return "" unless eligible?
      @lines, @emitted = [], []
      @steps.each { |node| emit_scalar(node.id) }
      result = "scalar_#{@result.id}"
      boxed = case @result.type
              when :integer then "LONG2FIX(#{result})"
              when :boolean then "#{result} ? Qtrue : Qfalse"
              when :nil then "Qnil"
              end
      checks = @constructions.map do |node|
        "{#{node[:pieces].length}, #{node[:reserve]}, {#{node[:pieces].join(', ')}}}"
      end.join(",\n")
      integer_guards = @integer_inputs.keys.map { |argument| "if (!RB_FIXNUM_P(argv[#{argument}])) return Qundef;" }.join("\n")
      <<~C
        static VALUE tumbler_scalar_#{@index}(VALUE *argv) {
          VALUE atoms[] = {#{@atoms.join(', ')}};
          static const struct tumbler_string_check checks[] = {#{checks}};
          static const int literals[] = {#{literal_indices.join(', ')}};
          long lengths[#{@atoms.length}];
          int ranges[#{@atoms.length}];
          rb_encoding *encoding;
          #{integer_guards}
          if (!tumbler_fast_eligible(0, NULL, #{@integer_mask})) return Qundef;
          if (!tumbler_check_strings(#{@atoms.length}, atoms, #{@constructions.length}, checks,
              literals, #{@uses_plus ? 1 : 0}, 1, lengths, ranges, &encoding)) return Qundef;
          #{@nodes.map { |node| "long scalar_#{node.id};" }.join("\n")}
          #{@lines.join("\n")}
          return #{boxed};
        }
      C
    end

    def entry
      return "" unless eligible?
      <<~C
        VALUE scalar_result = tumbler_scalar_#{@index}(argv);
        if (scalar_result != Qundef) return scalar_result;
      C
    end
  end
end
