# frozen_string_literal: true

module Tumbler
  # Whole-expression proof: only readonly parameters, left-associated String#+
  # candidates, and no escaping intermediates or evaluation-time effects.
  class StringConcat
    MAX_PARTS = 16
    attr_reader :parameters

    def initialize(method)
      @method = method
      body = method[:body]
      @parameters = flatten(body[:body].first) if body[:op] == "sequence" && body[:body].length == 1
      @parameters = nil unless @parameters && (3..MAX_PARTS).cover?(@parameters.length)
    end

    def flatten(node)
      return nil unless node
      if node[:op] == "read" && @method[:parameters].include?(node[:name])
        [@method[:parameters].index(node[:name])]
      elsif node[:op] == "send" && node[:operator] == "+" && node[:argument][:op] == "read"
        left = flatten(node[:receiver])
        right = flatten(node[:argument])
        left && right && left + right
      end
    end

    def eligible?
      !@parameters.nil?
    end

    def entry
      return "" unless eligible?

      values = @parameters.map { |index| "argv[#{index}]" }.join(", ")
      <<~C
        VALUE parts[] = {#{values}};
        VALUE joined = tumbler_concat_parts(#{@parameters.length}, parts);
        if (joined != Qundef) return joined;
      C
    end
  end
end
