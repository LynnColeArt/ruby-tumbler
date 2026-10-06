# frozen_string_literal: true

module Tumbler
  # This proof uses syntax/data flow, never observed types or call profiles.
  # A standalone, dominating lambda assignment must have exactly one write and
  # only direct .call reads. No nested lambda body is expanded in this pass.
  class OwnedEscape
    attr_reader :method, :report
    def initialize(method, methods = [])
      @method = Marshal.load(Marshal.dump(method))
      @report = {elided: [], rejected: []}
      @serial = 0
      @methods = methods
      body = @method[:body]
      return unless body[:op] == 'sequence'
      definitions = body[:body].each_with_index.select { |n, _| n[:op] == 'write' && n[:value][:op] == 'closure' }
      definitions.each do |_, position|
        definition = body[:body][position]
        name, closure = definition[:name], definition[:value]
        reason = nil; calls = 0
        reason = 'ordinary block requires its lenient calling convention' if closure[:lambda] == false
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
      @method[:body] = expand_calls(expand_each(@method[:body]))
    end

    # Incoming blocks may only be queried or yielded. A syntactic builtin
    # iterator can retain the lexical block during this activation, but cannot
    # publish it. Named &block access and forwarding require a separate proof.
    def synchronous_block?(method)
      return false if method[:block_parameter]
      safe = true
      inspect = lambda do |value, iterator_block = false|
        case value
        when Hash
          if value[:op] == 'closure'
            safe = false unless iterator_block && value[:lambda] == false
            inspect.call(value[:body])
          else
            value.each do |key, child|
              builtin = key == :block && value[:op] == 'ruby_send' && value[:dispatch] == 'explicit' && value[:name] == 'each' && value[:arguments].empty?
              inspect.call(child, builtin)
            end
          end
        when Array then value.each { |child| inspect.call(child) }
        end
      end
      inspect.call(method[:body])
      safe
    end

    def expand_calls(value)
      case value
      when Hash
        return value if value[:op] == 'closure'
        result = value.to_h { |key, child| [key, expand_calls(child)] }
        block = value[:block]
        callee = @methods.find { |m| m[:name] == value[:name] }
        if value[:op] == 'ruby_send' && %w[implicit self].include?(value[:dispatch]) && callee && block && block[:op] == 'closure' && block[:lambda] == false
          nested = false
          visit(block[:body]) { |n, _, _| nested = true if n[:op] == 'closure' }
          if synchronous_block?(callee) && !nested
            result[:borrow_block] = true
            @report[:elided] << {name: "#{value[:name]}@#{value[:line]}", kind: 'guarded_method_block', calls: 1, line: value[:line], guard: 'current method body equals reviewed body', fallback: 'heap closure and shared cells'}
          else
            @report[:rejected] << {name: "#{value[:name]}@#{value[:line]}", reason: nested ? 'nested closure in passed block' : 'callee can expose incoming block'}
          end
        end
        result
      when Array then value.map { |child| expand_calls(child) }
      else value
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

    # The reviewed builtin Array#each cannot expose its syntactic block. Guard
    # the receiver and method at entry; do not dispatch []/length internally.
    # Nested closures keep their heap environments until a deeper proof exists.
    def expand_each(value)
      case value
      when Hash
        return value if value[:op] == 'closure'
        block = value[:block]
        if value[:op] == 'ruby_send' && value[:dispatch] == 'explicit' && value[:name] == 'each' && value[:arguments].empty? && block && block[:op] == 'closure' && block[:lambda] == false
          nested = false
          visit(block[:body]) { |n, _, _| nested = true if n[:op] == 'closure' }
          unless nested
            @serial += 1
            locals = (block[:parameters] + block[:locals]).uniq.to_h do |local|
              fresh = "__tumbler_each_#{@serial}_#{local}"
              fresh += '_' while (@method[:parameters] + @method[:locals]).include?(fresh)
              @method[:locals] << fresh
              [local, fresh]
            end
            @report[:elided] << {name: "Array#each@#{value[:line]}", calls: 1, line: value[:line], kind: 'array_each_block'}
            return {op: 'local_each', receiver: expand_each(value[:receiver]), parameters: block[:parameters].map { |p| locals.fetch(p) }, locals: locals.values, body: rename(block[:body], locals), line: value[:line]}
          end
        end
        value.to_h { |key, child| [key, expand_each(child)] }
      when Array then value.map { |child| expand_each(child) }
      else value
      end
    end
  end
end
