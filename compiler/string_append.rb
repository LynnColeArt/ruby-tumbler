# frozen_string_literal: true

module Tumbler
  # Recognize only `@buffer << value; self`. Preserve each original append and
  # delegate mutation, encoding, freezing, and allocation to CRuby's String API.
  class StringAppend
    def initialize(method)
      @method = method
      body = method.dig(:body, :body)
      return unless method[:required] == 1 && method[:parameters].length == 1 &&
                    body&.length == 2 && body[1][:op] == 'self'
      call = body[0]
      argument = call[:arguments]&.first
      return unless call[:op] == 'ruby_send' && call[:name] == '<<' &&
                    call[:dispatch] == 'explicit' && !call[:context] &&
                    call[:keywords].empty? && call[:receiver][:op] == 'ivar_read' &&
                    call[:arguments].length == 1 && argument[:op] == 'read' &&
                    argument[:name] == method[:parameters][0]
      @ivar = call[:receiver][:id]
    end

    def eligible? = !@ivar.nil?

    def entry(index:, enabled:)
      return '' unless eligible?
      <<~C
        #{enabled ? "VALUE appended = class_string_append(self, values[0], #{@ivar}); if (appended != Qundef) return appended;" : ''}
        return class_original_append(self, values[0], #{index});
      C
    end

    def report
      return unless eligible?
      {method: @method[:name], ivar: @ivar, inputs: 'mutable plain String buffer and exact plain String input',
       operation: 'one CRuby String append at the original effect boundary',
       result: 'original self', failure: 'captured original Ruby body before mutation',
       commit: 'no bailout after rb_str_concat begins'}
    end
  end
end
