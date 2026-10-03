# frozen_string_literal: true

module Tumbler
  # Byte windows are compiler values. Bounds and built-in dependencies select a
  # pure region; no String wrapper is needed until a window escapes to Ruby.
  class ByteViews
    class Ineligible < StandardError; end
    MAX_NODES = 128
    MAX_VIEWS = 64
    MAX_ARRAYS = 64
    MAX_SCAN = 65_536
    Parameter = Struct.new(:index)
    Window = Struct.new(:id, :source, :parent, :offset, :count, keyword_init: true)
    Number = Struct.new(:id, :op, :data, keyword_init: true)
    Aggregate = Struct.new(:id, :values, keyword_init: true)

    def initialize(method, index)
      @method, @index = method, index
      @environment = method[:parameters].each_with_index.to_h { |name, n| [name, Parameter.new(n)] }
      @sources, @integer_inputs, @views, @nodes, @steps = {}, {}, [], [], []
      @lengths, @scans, @dependencies, @constants = {}, {}, {}, {}
      @mask, @arrays, @logical_scans = 0, 0, 0
      body = method[:body]
      return unless body[:op] == 'sequence' && (1..64).cover?(body[:body].length)
      begin
        body[:body].each do |node|
          @result = value(node)
          @steps << @result if @result.is_a?(Number)
        end
        raise Ineligible if @result.is_a?(Parameter) || @views.empty?
        @eligible = ENV['TUMBLER_DISABLE_BYTE_VIEWS'] != '1'
      rescue Ineligible
        @eligible = false
      end
    end

    def eligible?
      @eligible
    end

    def number(op, data)
      raise Ineligible if @nodes.length >= MAX_NODES
      node = Number.new(id: @nodes.length, op: op, data: data)
      @nodes << node
      node
    end

    def integer(value)
      return value if value.is_a?(Number) && value.op != 'nil'
      raise Ineligible unless value.is_a?(Parameter)
      @integer_inputs[value.index] ||= number('argument', { index: value.index })
    end

    def window(value)
      return value if value.is_a?(Window)
      raise Ineligible unless value.is_a?(Parameter)
      @sources[value.index] ||= Window.new(id: "source#{value.index}", source: value.index)
    end

    def value(node)
      case node[:op]
      when 'read' then @environment.fetch(node[:name]) { raise Ineligible }
      when 'write' then @environment[node[:name]] = value(node[:value])
      when 'integer' then @constants[node[:value]] ||= number('literal', { value: node[:value] })
      when 'nil' then number('nil', {})
      when 'sequence'
        raise Ineligible unless node[:body].length == 1
        value(node[:body].first)
      when 'byteslice'
        parent = window(value(node[:receiver]))
        offset, count = node[:arguments].map { |argument| integer(value(argument)) }
        raise Ineligible if @views.length >= MAX_VIEWS
        result = Window.new(id: "window#{@views.length}", source: parent.source,
                            parent: parent, offset: offset, count: count)
        @views << result
        @steps << result
        @dependencies['byteslice'] = true
        result
      when 'bytesize'
        view = window(value(node[:receiver]))
        @dependencies['bytesize'] = true
        @lengths[view.id] ||= number('length', { view: view })
      when 'getbyte'
        view = window(value(node[:receiver]))
        position = integer(value(node[:arguments].first))
        @dependencies['getbyte'] = true
        number('byte', { view: view, position: position })
      when 'send'
        left, right = integer(value(node[:receiver])), integer(value(node[:argument]))
        raise Ineligible unless %w[+ - *].include?(node[:operator])
        @mask |= 1 << Frontend::OPERATORS.index(node[:operator].to_sym)
        number('operator', { operator: node[:operator], left: left, right: right })
      when 'array'
        raise Ineligible if @arrays >= MAX_ARRAYS
        @arrays += 1
        id = "array#{@arrays}"
        children = node[:values].map { |child| value(child) }
        raise Ineligible if children.any? { |child| child.is_a?(Parameter) }
        @steps.concat(children.grep(Number))
        Aggregate.new(id: id, values: children)
      when 'while' then reduction(node)
      else raise Ineligible
      end
    end

    def zero?(node)
      node.is_a?(Number) && node.op == 'literal' && node.data[:value].zero?
    end

    def read?(node, name)
      node[:op] == 'read' && node[:name] == name
    end

    def reduction(node)
      condition, body = node[:condition], node[:body]
      raise Ineligible unless condition[:op] == 'send' && condition[:operator] == '<' &&
                              condition[:receiver][:op] == 'read' && body[:op] == 'sequence' && body[:body].length == 2
      index_name = condition[:receiver][:name]
      bound = value(condition[:argument])
      raise Ineligible unless bound.is_a?(Number) && bound.op == 'length' && zero?(@environment[index_name])
      sum_write, index_write = body[:body]
      raise Ineligible unless sum_write[:op] == 'write' && index_write[:op] == 'write' && index_write[:name] == index_name
      sum_name = sum_write[:name]
      raise Ineligible if sum_name == index_name || !zero?(@environment[sum_name])
      addition, increment = sum_write[:value], index_write[:value]
      raise Ineligible unless addition[:op] == 'send' && addition[:operator] == '+' && read?(addition[:receiver], sum_name) &&
                              increment[:op] == 'send' && increment[:operator] == '+' && read?(increment[:receiver], index_name) &&
                              increment[:argument][:op] == 'integer' && increment[:argument][:value] == 1
      byte = addition[:argument]
      raise Ineligible unless byte[:op] == 'getbyte' && read?(byte[:arguments].first, index_name)
      view = window(value(byte[:receiver]))
      raise Ineligible unless view.id == bound.data[:view].id
      @dependencies['getbyte'] = true
      @mask |= (1 << Frontend::OPERATORS.index(:+)) | (1 << Frontend::OPERATORS.index(:<))
      @logical_scans += 1
      scan = @scans[view.id] ||= number('sum', { view: view })
      @steps << scan
      @environment[sum_name], @environment[index_name] = scan, bound
      number('nil', {})
    end

    def emit_number(node)
      return 'Qnil' if node.op == 'nil'
      name = "number#{node.id}"
      return name if @emitted[node.id]
      data = node.data
      case node.op
      when 'literal' then @lines << "long #{name} = #{data[:value]}L;"
      when 'argument' then @lines << "long #{name} = FIX2LONG(argv[#{data[:index]}]);"
      when 'length'
        emit_window(data[:view])
        @lines << "long #{name} = length_#{data[:view].id};"
      when 'operator'
        left, right = emit_number(data[:left]), emit_number(data[:right])
        intrinsic = { '+' => 'add', '-' => 'sub', '*' => 'mul' }.fetch(data[:operator])
        @lines << "long #{name};"
        @lines << "if (__builtin_#{intrinsic}_overflow(#{left}, #{right}, &#{name}) || #{name} < -4611686018427387904L || #{name} > 4611686018427387903L) return Qundef;"
      when 'byte', 'sum'
        view = data[:view]
        emit_window(view)
        if node.op == 'sum'
          @lines << "if (length_#{view.id} > #{MAX_SCAN}) return Qundef;"
          @lines << "long #{name} = (long)tumbler_sum_bytes((const unsigned char *)RSTRING_PTR(argv[#{view.source}]) + start_#{view.id}, length_#{view.id});"
        else
          position = emit_number(data[:position])
          @lines << "long position_#{node.id} = #{position};"
          @lines << "if (position_#{node.id} < 0) position_#{node.id} += length_#{view.id};"
          @lines << "if (position_#{node.id} < 0 || position_#{node.id} >= length_#{view.id}) return Qundef;"
          @lines << "long #{name} = ((const unsigned char *)RSTRING_PTR(argv[#{view.source}]))[start_#{view.id} + position_#{node.id}];"
        end
      end
      @emitted[node.id] = true
      name
    end

    def emit_window(view)
      return if @emitted_views[view.id]
      if view.parent
        emit_window(view.parent)
        offset, count = emit_number(view.offset), emit_number(view.count)
        @lines << "long relative_#{view.id} = #{offset};"
        @lines << "if (relative_#{view.id} < 0) relative_#{view.id} += length_#{view.parent.id};"
        @lines << "if (relative_#{view.id} < 0 || relative_#{view.id} > length_#{view.parent.id} || #{count} < 0) return Qundef;"
        @lines << "long length_#{view.id} = #{count} < length_#{view.parent.id} - relative_#{view.id} ? #{count} : length_#{view.parent.id} - relative_#{view.id};"
        @lines << "long start_#{view.id} = start_#{view.parent.id} + relative_#{view.id};"
      else
        @lines << "long start_#{view.id} = 0, length_#{view.id} = RSTRING_LEN(argv[#{view.source}]);"
        @lines << "if (length_#{view.id} > 4611686018427387903L) return Qundef;"
      end
      @emitted_views[view.id] = true
    end

    def definition
      return '' unless eligible?
      @lines, @emitted, @emitted_views = [], {}, {}
      @steps.each { |node| node.is_a?(Window) ? emit_window(node) : emit_number(node) }
      outputs, roots, materialized = [], [], {}
      materialize = lambda do |node|
        if node.is_a?(Number)
          next 'Qnil' if node.op == 'nil'
          next "LONG2FIX(#{emit_number(node)})"
        end
        next materialized[node.id] if materialized.key?(node.id)
        if node.is_a?(Window) && !node.parent
          next "argv[#{node.source}]"
        end
        name = "output#{roots.length}"
        roots << name
        materialized[node.id] = name
        if node.is_a?(Window)
          emit_window(node)
          outputs << "#{name} = tumbler_copy_byte_view(pinned[#{node.source}], start_#{node.id}, length_#{node.id});"
        else
          fields = node.values.map { |child| materialize.call(child) }
          outputs << "VALUE fields_#{name}[#{[fields.length, 1].max}] = {#{fields.empty? ? 'Qnil' : fields.join(', ')}};"
          outputs << "#{name} = rb_ary_new_from_values(#{fields.length}, fields_#{name});"
        end
        name
      end
      @views.each { |view| materialize.call(view) } if ENV['TUMBLER_MATERIALIZE_BYTE_VIEWS'] == '1'
      result = materialize.call(@result)
      <<~C
        static VALUE tumbler_views_#{@index}(VALUE *argv) {
          if (!tumbler_fast_eligible(0, NULL, #{@mask}) || !tumbler_byte_dependencies(#{dependency_mask})) return Qundef;
          #{@sources.keys.map { |i| "if (!RB_TYPE_P(argv[#{i}], T_STRING) || CLASS_OF(argv[#{i}]) != rb_cString) return Qundef;" }.join("\n")}
          #{@integer_inputs.keys.map { |i| "if (!RB_FIXNUM_P(argv[#{i}])) return Qundef;" }.join("\n")}
          #{@lines.join("\n")}
          #{roots.empty? ? '' : "volatile VALUE pinned[#{[@method[:parameters].length, 1].max}];\nfor (int i = 0; i < #{@method[:parameters].length}; ++i) pinned[i] = argv[i];"}
          #{roots.map { |name| "volatile VALUE #{name} = Qnil;" }.join("\n")}
          #{outputs.join("\n")}
          #{roots.map { |name| "RB_GC_GUARD(#{name});" }.join("\n")}
          #{roots.empty? ? '' : "for (int i = 0; i < #{@method[:parameters].length}; ++i) RB_GC_GUARD(pinned[i]);"}
          return #{result};
        }
      C
    end

    def dependency_mask
      %w[byteslice bytesize getbyte].each_with_index.sum { |name, i| @dependencies[name] ? 1 << i : 0 }
    end

    def entry
      eligible? ? "VALUE view_result = tumbler_views_#{@index}(argv);\nif (view_result != Qundef) return view_result;" : ''
    end

    def report
      return nil unless eligible?
      { name: @method[:name], views: @views.length, scalar_nodes: @nodes.length,
        string_dependencies: @dependencies.keys, integer_mask: @mask,
        original_scans: @logical_scans, distinct_scans: @scans.length,
        max_scan_bytes: MAX_SCAN, result_type: @result.class.name.split('::').last,
        forced_materialization: ENV['TUMBLER_MATERIALIZE_BYTE_VIEWS'] == '1',
        vectorization_enabled: ENV['TUMBLER_DISABLE_VIEW_VECTORIZE'] != '1' }
    end
  end
end
