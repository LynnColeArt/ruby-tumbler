# frozen_string_literal: true

module Tumbler
  # Calls retain Ruby meaning until a backend or a guarded region chooses a
  # representation. Compatibility projections keep the existing passes usable.
  class SemanticPipeline
    CALL_EFFECTS = %w[dispatch callback heap_read heap_write allocate raise safepoint].freeze
    attr_reader :methods, :integer_paths, :typed_paths, :continuations

    def initialize(methods, backend:)
      @backend = backend
      @methods = backend == :kernel ? transform(methods) { |node| normalize(node) } : Marshal.load(Marshal.dump(methods))
      candidates = transform(@methods) { |node| candidate(node) }
      @integer_paths = candidates.each_with_index.map { |method, index| IntegerFastPath.new(method, index) }
      @typed_paths = candidates.each_with_index.map { |method, index| TypedCalls.new(method, index, candidates) }
      @continuations = candidates.each_with_index.map do |method, index|
        next unless backend == :class && enabled? && ENV['TUMBLER_DISABLE_CONTINUATIONS'] != '1'
        next if method[:native_signature]
        next if @integer_paths[index].eligible? || @typed_paths[index].eligible?
        plan = Continuation.new(method, index, candidates)
        plan if plan.eligible?
      end
    end

    def enabled?
      ENV['TUMBLER_DISABLE_SEMANTIC_SPECIALIZATION'] != '1'
    end

    def transform(value, &rewrite)
      case value
      when Hash
        node = value.to_h { |key, child| [key, transform(child, &rewrite)] }
        node[:op] ? rewrite.call(node) : node
      when Array then value.map { |child| transform(child, &rewrite) }
      else value
      end
    end

    def normalize(node)
      receiver, arguments, name, dispatch = case node[:op]
      when 'call' then [{op: 'self'}, node[:arguments], node[:name], 'implicit']
      when 'send' then [node[:receiver], [node[:argument]], node[:operator], 'explicit']
      when 'bytesize', 'to_s' then [node[:receiver], [], node[:op], 'explicit']
      when 'byteslice', 'getbyte' then [node[:receiver], node[:arguments], node[:op], 'explicit']
      else return node
      end
      {op: 'ruby_send', name: name, receiver: receiver, arguments: arguments,
       keywords: [], dispatch: dispatch, context: false, kernel_op: node[:op], line: node[:line]}
    end

    # These are *candidates*, not claims about a dynamic send. The existing
    # analyzers reject unknown operations and supply operator/method guards.
    def candidate(node)
      return node unless node[:op] == 'ruby_send'
      return node unless node[:keywords].empty? && !node[:context]
      if Frontend::OPERATORS.include?(node[:name].to_sym) && node[:arguments].length == 1
        {op: 'send', operator: node[:name], receiver: node[:receiver], argument: node[:arguments][0], line: node[:line]}
      elsif node[:dispatch] == 'explicit' && node[:name] == 'bytesize' && node[:arguments].empty?
        # Only the String analyzer accepts this projection, under exact-class
        # and public built-in bytesize guards. Generic lowering retains the send.
        {op: 'bytesize', receiver: node[:receiver], line: node[:line]}
      elsif %w[implicit self].include?(node[:dispatch])
        {op: 'call', name: node[:name], arguments: node[:arguments], line: node[:line]}
      else
        node
      end
    end

    def lower
      transform(@methods) do |node|
        if @backend == :class && node[:op] == 'chilled_string'
          {op: 'bridge', values: [], site: node[:site], kind: 'chilled_literal', line: node[:line]}
        elsif @backend == :class && %w[ruby_send lexical_constant].include?(node[:op])
          values = if node[:op] == 'lexical_constant'
            []
          else
            (node[:dispatch] == 'explicit' ? [node[:receiver]] : []) + node[:arguments] + node[:keywords].map { |keyword| keyword[:value] } + [node[:forwarded_block]].compact
          end
          {op: 'bridge', values: values, site: node[:site], kind: node[:kind], line: node[:line]}
        elsif node[:op] == 'ruby_send' && @backend == :kernel
          case node.fetch(:kernel_op)
          when 'call' then {op: 'call', name: node[:name], arguments: node[:arguments], line: node[:line]}
          when 'send' then {op: 'send', operator: node[:name], receiver: node[:receiver], argument: node[:arguments][0], line: node[:line]}
          else {op: node[:kernel_op], receiver: node[:receiver], arguments: node[:arguments], line: node[:line]}
          end
        else
          node
        end
      end
    end

    def intrinsic_effects(node)
      case node[:op]
      when 'ruby_send', 'lexical_constant', 'stringify' then CALL_EFFECTS
      when 'ivar_read' then %w[heap_read raise]
      when 'ivar_write' then %w[heap_write raise]
      when 'array', 'hash', 'interpolate' then CALL_EFFECTS
      when 'string' then node[:mutable] ? CALL_EFFECTS : []
      when 'while' then %w[raise safepoint]
      when 'integer', 'boolean', 'nil', 'self', 'read', 'write', 'sequence', 'if', 'logical', 'symbol' then []
      else CALL_EFFECTS # Unknown operations are never assumed pure.
      end
    end

    def report
      summaries = @methods.each_with_index.map do |method, index|
        effects, barriers = [], []
        transform(method[:body]) do |node|
          local = intrinsic_effects(node)
          effects |= local
          barriers << node.slice(:op, :name, :path, :site, :line).merge(effects: local) unless local.empty?
          node
        end
        {name: method[:name], generic_effects: effects.sort, barriers: barriers,
         guarded_integer: enabled? && @integer_paths[index].eligible?,
         guarded_calls: enabled? ? @typed_paths[index].report : nil,
         continuation: @continuations[index]&.report,
         restart: 'only a fully guarded region with no Ruby calls, allocations, safepoints, or visible writes'}
      end
      {schema_version: 1, backend: @backend, methods: @methods, summaries: summaries,
       specialization_enabled: enabled?, generic_representation: 'rooted Ruby VALUE slots',
       candidate_representation: 'guarded immediate scalars; materialize the result at the region exit'}
    end
  end
end
