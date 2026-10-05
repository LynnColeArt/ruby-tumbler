# frozen_string_literal: true

module Tumbler
  # This proof uses syntax/data flow, never observed types or call profiles.
  # A standalone, dominating lambda assignment must have exactly one write and
  # only direct .call reads. No nested lambda body is expanded in this pass.
  class OwnedEscape
    attr_reader :method, :report
    def initialize(method)
      @method = Marshal.load(Marshal.dump(method))
      @report = {elided: [], rejected: []}
      @serial = 0
      body = @method[:body]
      return unless body[:op] == 'sequence'
      definitions = body[:body].each_with_index.select { |n, _| n[:op] == 'write' && n[:value][:op] == 'closure' }
      definitions.each do |_, position|
        definition = body[:body][position]
        name, closure = definition[:name], definition[:value]
        reason = nil; calls = 0
        reason = 'definition result can escape' if position == body[:body].length - 1
        visit(closure[:body]) { |n, _, _| reason ||= 'nested closure' if n[:op] == 'closure' }
        body[:body].each_with_index do |statement, index|
          visit(statement) do |node, parent, key|
            if node[:name] == name && %w[read write].include?(node[:op])
              if node.equal?(definition)
                next
              elsif node[:op] == 'read' && index > position && node.fetch(:depth, 0).zero? &&
                    parent && parent[:op] == 'ruby_send' && parent[:name] == 'call' &&
                    parent[:dispatch] == 'explicit' && key == :receiver && parent[:keywords].empty? && !parent[:context]
                calls += 1
              else
                reason ||= 'binding escapes, is reassigned, or lacks dominance'
              end
            end
          end
        end
        # Reads from a different lambda cannot use its caller's frame bindings.
        body[:body].each do |statement|
          visit(statement) do |node, _, _|
            next unless node[:op] == 'closure'
            visit(node[:body]) { |child, _, _| reason ||= 'closure captures the callable' if child[:op] == 'read' && child[:name] == name }
          end
        end
        reason ||= 'no direct calls' if calls.zero?
        if reason
          @report[:rejected] << {name: name, reason: reason}
          next
        end
        body[:body][position] = {op: 'nil', line: definition[:line]}
        body[:body] = body[:body].map { |statement| expand(statement, name, closure) }
        @report[:elided] << {name: name, calls: calls, line: definition[:line]}
      end
    end

    def visit(value, parent = nil, key = nil, &block)
      case value
      when Hash
        block.call(value, parent, key) if value[:op]
        value.each { |k, child| visit(child, value, k, &block) }
      when Array then value.each { |child| visit(child, parent, key, &block) }
      end
    end

    def rename(value, locals)
      case value
      when Hash
        result = value.to_h { |k, child| [k, rename(child, locals)] }
        if %w[read write].include?(value[:op])
          depth = value.fetch(:depth, 0)
          raise Unsupported, 'invalid local lambda capture depth' unless depth <= 1
          result[:name] = locals.fetch(value[:name]) if depth.zero?
          result[:depth] = 0
        end
        result
      when Array then value.map { |child| rename(child, locals) }
      else value
      end
    end

    def expand(value, name, closure)
      case value
      when Hash
        if value[:op] == 'ruby_send' && value[:name] == 'call' && value[:receiver][:op] == 'read' && value[:receiver][:name] == name
          @serial += 1
          locals = (closure[:parameters] + closure[:locals]).uniq.to_h do |local|
            fresh = "__tumbler_local_#{@serial}_#{local}"
            fresh += '_' while (@method[:parameters] + @method[:locals]).include?(fresh)
            @method[:locals] << fresh
            [local, fresh]
          end
          {op: 'local_closure_call', arguments: expand(value[:arguments], name, closure), parameters: closure[:parameters].map { |p| locals.fetch(p) },
           locals: locals.values, body: rename(closure[:body], locals), line: value[:line]}
        else
          value.to_h { |k, child| [k, expand(child, name, closure)] }
        end
      when Array then value.map { |child| expand(child, name, closure) }
      else value
      end
    end
  end
end
