# frozen_string_literal: true
module Tumbler
  # A complete terminal region: a chilled literal multiplied by an immediate
  # argument or an ivar read. No callback/effectful argument is moved or replayed.
  class LiteralRepeat
    def initialize(method)
      node = method[:body]
      node = node[:body].first if node[:op] == 'sequence' && node[:body].length == 1
      return unless node[:op] == 'ruby_send' && node[:name] == '*' &&
        node[:keywords].empty? && !node[:context] && node[:arguments].length == 1 &&
        node[:receiver][:op] == 'chilled_string'
      argument = node[:arguments].first
      @count = case argument[:op]
      when 'ivar_read' then "rb_ivar_get(self, class_ids[#{argument[:id]}])"
      when 'read'
        position = method[:parameters].index(argument[:name])
        "values[#{position}]" if position
      end
      @literal = node[:receiver][:literal] if @count
    end

    def eligible? = !@literal.nil?

    def entry
      return '' unless eligible?
      <<~C
        VALUE repeated = class_literal_repeat(#{@literal}, #{@count});
        if (repeated != Qundef) { class_literal_repeat_count++; return repeated; }
      C
    end
  end
end
