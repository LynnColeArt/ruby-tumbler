# frozen_string_literal: true
module Tumbler
  # Recognize a bounded indexed Array-body reduction in semantic IR. Names of
  # parameters and locals are inferred; no method-name whitelist is involved.
  class OwnedConsumer
    attr_reader :dependencies, :mask
    def self.sequence(node)
      node && node[:op] == 'sequence' ? node[:body] : [node]
    end
    def self.read?(node, name) = node && node[:op] == 'read' && node[:name] == name
    def self.integer?(node, value) = node && node[:op] == 'integer' && node[:value] == value
    def self.send?(node, name, argc)
      node && node[:op] == 'ruby_send' && node[:name] == name && node[:arguments].length == argc &&
        node[:keywords].empty? && !node[:context] && node[:dispatch] == 'explicit'
    end
    def self.one(node)
      values = sequence(node)
      values.length == 1 ? values.first : nil
    end
    def initialize(method)
      @eligible = false
      @dependencies, @mask = [method[:name]], 0
      return unless method[:parameters].length == 2
      response, limit = method[:parameters]
      statements = self.class.sequence(method[:body])
      return unless statements.length == 5
      body_write, index_write, sum_write, loop_node, result = statements
      return unless [body_write, index_write, sum_write].all? { |n| n && n[:op] == 'write' }
      body, index, sum = [body_write, index_write, sum_write].map { |n| n[:name] }
      return unless ([response, limit, body, index, sum].uniq.length == 5)
      get = self.class.one(body_write[:value])
      return unless self.class.send?(get, '[]', 1) && self.class.read?(get[:receiver], response) && self.class.integer?(get[:arguments][0], 2)
      return unless self.class.integer?(self.class.one(index_write[:value]), 0) && self.class.integer?(self.class.one(sum_write[:value]), 0)
      return unless loop_node && loop_node[:op] == 'while' && self.class.read?(self.class.one(result), sum)
      condition = loop_node[:condition]
      return unless condition[:op] == 'logical' && condition[:kind] == 'and'
      left, right = condition.values_at(:left, :right)
      return unless self.class.send?(left, '<', 1) && self.class.read?(left[:receiver], index) && self.class.send?(right, '<', 1) && self.class.read?(right[:receiver], index) && self.class.read?(right[:arguments][0], limit)
      size = left[:arguments][0]
      return unless (self.class.send?(size, 'size', 0) || self.class.send?(size, 'length', 0)) && self.class.read?(size[:receiver], body)
      writes = self.class.sequence(loop_node[:body])
      return unless writes.length == 2 && writes.all? { |n| n[:op] == 'write' } && writes.map { |n| n[:name] } == [sum, index]
      add, increment = writes.map { |n| self.class.one(n[:value]) }
      return unless self.class.send?(add, '+', 1) && self.class.read?(add[:receiver], sum)
      bytes = add[:arguments][0]
      return unless self.class.send?(bytes, 'bytesize', 0)
      chunk = bytes[:receiver]
      return unless self.class.send?(chunk, '[]', 1) && self.class.read?(chunk[:receiver], body) && self.class.read?(chunk[:arguments][0], index)
      return unless self.class.send?(increment, '+', 1) && self.class.read?(increment[:receiver], index) && self.class.integer?(increment[:arguments][0], 1)
      @mask = [0, 3, 9, 11, size[:name] == 'size' ? 13 : 27].sum { |bit| 1 << bit }
      @eligible = true
    end
    def eligible? = @eligible
    def c(index)
      <<~C
        static int owned_consumer_#{index}(RTState *state, RTValue *arguments, RTValue *result) {
          if (!rt_value_kind(arguments[0],RT_ARRAY) || !rt_small(arguments[1])) return 0;
          RTObject *response=(RTObject *)arguments[0];
          if (response->length < 3 || !rt_value_kind(response->as.cells.items[2],RT_ARRAY)) return 0;
          RTObject *body=(RTObject *)response->as.cells.items[2];
          int64_t limit=rt_unbox(arguments[1]),total=0;
          size_t count=limit <= 0 ? 0 : (uint64_t)limit < body->length ? (size_t)limit : body->length;
          if (count > 2048) return 0;
          for (size_t i=0;i<count;++i) {
            if (rt_cancelled && !state->cleanup_depth) { state->error=8;state->error_name=NULL;return -1; }
            RTValue chunk=body->as.cells.items[i];
            if (!rt_value_kind(chunk,RT_STRING)) return 0;
            size_t length=((RTObject *)chunk)->length;
            if (length > (uint64_t)(RT_MAX_INT-total)) return 0;
            total+=(int64_t)length;
          }
          *result=rt_box(total);state->consumer_calls++;return 1;
        }
      C
    end
  end

  # A symbolic view of an already-proven pure constructor. It is used only when
  # a scalar consumer prevents every constructed object's identity from escaping.
  # Decimal Strings and unknown values are deliberately not virtual body chunks.
  class OwnedProducerView
    attr_reader :dependencies, :mask, :chunks
    def initialize(method, bytecode, methods)
      @eligible = false
      proof = OwnedGraphs.new(method, bytecode, methods)
      return unless proof.eligible? && method[:parameters].length == 1
      @dependencies, @mask = proof.dependencies, proof.mask
      slots = {0 => {kind: :string, parts: ['arguments[0]']}}
      result = nil
      bytecode.code.each do |ins|
        dst = ins[:dst]
        case ins[:op]
        when 'RT_INT' then slots[dst] = {kind: :integer}
        when 'RT_BOOL' then slots[dst] = {kind: :boolean}
        when 'RT_LOAD_NIL' then slots[dst] = {kind: :nil}
        when 'RT_LOAD_SELF' then slots[dst] = {kind: :self}
        when 'RT_LITERAL' then slots[dst] = {kind: :string, parts: ["state->literals[#{ins[:id]}]"]}
        when 'RT_MOVE' then slots[dst] = slots.fetch(ins[:a])
        when 'RT_ARRAY_NEW' then slots[dst] = {kind: :array, items: ins[:arguments].map { |i| slots.fetch(i) }}
        when 'RT_HASH_NEW' then slots[dst] = {kind: :hash}
        when 'RT_BYTESIZE' then slots[dst] = {kind: :integer}
        when 'RT_BUILTIN'
          if ins[:immediate] == 1
            slots[dst] = slots.fetch(ins[:arguments][1])
          else
            source = slots.fetch(ins[:a])
            slots[dst] = source[:kind] == :string ? source : {kind: :decimal_string}
          end
        when 'RT_CALL'
          callee = methods[ins[:id]]
          args = ins[:arguments].map { |i| slots.fetch(i) }
          return unless args.all? { |value| value[:parts] }
          # A virtual constructed String is a stable byte value here: no
          # aliases can be observed by the terminal scalar consumer.
          bindings = callee[:parameters].zip(args.map { |arg| [arg[:parts], false] }).to_h
          strings = OwnedStrings.new(callee, methods, bindings: bindings)
          return unless strings.eligible?
          @dependencies |= strings.dependencies; @mask |= strings.mask
          slots[dst] = strings.length_only ? {kind: :integer} : {kind: :string, parts: strings.parts}
        when 'RT_RETURN' then result = slots.fetch(ins[:a])
        else return
        end
      end
      return unless result && result[:kind] == :array && result[:items].length >= 3
      body = result[:items][2]
      return unless body[:kind] == :array && body[:items].all? { |chunk| chunk[:kind] == :string && chunk[:parts] && chunk[:parts].length <= 64 }
      @chunks = body[:items].map { |chunk| chunk[:parts] }
      @eligible = true
    end
    def eligible? = @eligible
  end

  class OwnedResponseFusion
    attr_reader :dependencies, :mask
    def initialize(method, methods, bytecodes, consumers)
      @eligible = false
      return unless method[:parameters].length == 2
      call = OwnedConsumer.one(method[:body])
      return unless local_call?(call, 2) && OwnedConsumer.read?(call[:arguments][1], method[:parameters][1])
      consumer_index = methods.index { |m| m[:name] == call[:name] }
      return unless consumer_index && consumers[consumer_index].eligible?
      producer_call = call[:arguments][0]
      return unless local_call?(producer_call, 1) && OwnedConsumer.read?(producer_call[:arguments][0], method[:parameters][0])
      producer_index = methods.index { |m| m[:name] == producer_call[:name] }
      return unless producer_index
      view = OwnedProducerView.new(methods[producer_index], bytecodes[producer_index], methods)
      return unless view.eligible?
      @dependencies = [method[:name]] | consumers[consumer_index].dependencies | view.dependencies
      @mask = consumers[consumer_index].mask | view.mask
      @chunks, @eligible = view.chunks, true
    end
    def local_call?(node, argc)
      node && node[:op] == 'ruby_send' && %w[implicit self].include?(node[:dispatch]) &&
        node[:arguments].length == argc && node[:keywords].empty? && !node[:context]
    end
    def eligible? = @eligible
    def c(index)
      lengths = @chunks.each_with_index.map do |parts, i|
        <<~C
          RTValue parts_#{i}[]={#{parts.join(',')}};
          RTValue length_#{i}=rt_string_join(state,#{parts.length},parts_#{i},1);
          if(state->error) return -1;
          if(limit > #{i}) {
            int64_t size=rt_unbox(length_#{i});
            if(size > RT_MAX_INT-total) return 0;
            total+=size;
          }
        C
      end
      <<~C
        static int owned_fused_#{index}(RTState *state,RTValue *arguments,RTValue *result) {
          if(!rt_value_kind(arguments[0],RT_STRING) || !rt_small(arguments[1])) return 0;
          int64_t limit=rt_unbox(arguments[1]),total=0;
          (void)limit;
          #{lengths.join("\n")}
          *result=rt_box(total);state->fusion_calls++;return 1;
        }
      C
    end
  end
end
