# frozen_string_literal: true

module Tumbler
  # Whole-expression proof: only readonly parameters/literals, no escaping
  # intermediates or evaluation-time effects. Interpolation skips to_s only
  # after the runtime proves every input is an exact String.
  class StringConcat
    MAX_PARTS = 16
    attr_reader :parts, :kind

    def initialize(method)
      @method = method
      body = method[:body]
      if body[:op] == "sequence" && body[:body].length == 1
        expression = body[:body].first
        @kind = expression[:op] == "interpolate" ? "interpolation" : "plus"
        if @kind == "interpolation"
          pieces = expression[:parts].map { |part| flatten(part) }
          @parts = pieces.flatten(1) if pieces.all?
        else
          @parts = flatten(expression)
        end
      end
      @parts = nil unless @parts && (3..MAX_PARTS).cover?(@parts.length)
    end

    def flatten(node)
      return nil unless node
      case node[:op]
      when "sequence"
        flatten(node[:body].first) if node[:body].length == 1
      when "stringify"
        flatten(node[:value]) if @kind == "interpolation"
      when "read"
        index = @method[:parameters].index(node[:name])
        ["argv[#{index}]"] if index
      when "string"
        ["literal_values[#{node[:literal]}]"]
      when "send"
        if @kind == "plus" && node[:operator] == "+" && %w[read string].include?(node[:argument][:op])
          left, right = flatten(node[:receiver]), flatten(node[:argument])
          left && right && left + right
        end
      end
    end

    def eligible?
      !@parts.nil?
    end

    def entry
      return "" unless eligible?

      <<~C
        VALUE parts[] = {#{@parts.join(', ')}};
        VALUE joined = tumbler_concat_parts(#{@parts.length}, parts, #{@kind == 'plus' ? 1 : 0});
        if (joined != Qundef) return joined;
      C
    end
  end
end
