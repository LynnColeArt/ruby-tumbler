# frozen_string_literal: true
module Tumbler
  # Whole terminal method only. The block grammar was proven closed by the
  # frontend; generic execution still supplies a real Ruby block to overrides.
  class ArrayPredicate
    def initialize(method)
      node = method[:body]
      node = node[:body].first if node[:op] == 'sequence' && node[:body].length == 1
      @closed = node[:op] == 'ruby_send' && !node[:array_predicate].nil?
      return unless @closed &&
        node[:receiver][:op] == 'read' && node[:arguments].empty? && node[:keywords].empty?
      @position = method[:parameters].index(node[:receiver][:name])
      # Warmed YJIT's select intrinsic and the interpreter differ under mutation.
      # Leave select in its actual VM call-site context for this experiment.
      @kind = %w[reject detect].index(node[:name])
      @sites = node[:array_predicate]
    end

    def eligible? = !@position.nil? && !@kind.nil?
    def closed? = @closed

    def entry
      return '' unless eligible?
      <<~C
        VALUE classified = class_array_predicate(self, values[#{@position}], #{@kind}, #{@sites[:constant]}, #{@sites[:predicate]});
        if (classified != Qundef) return classified;
      C
    end
  end
end
