# frozen_string_literal: true

module Tumbler
  # Incoming blocks cannot be named or captured by these reviewed bodies.
  # Object-mode each can be overridden, so even iterator closures are excluded.
  # Guards select from current body IDs, never a profiled receiver class.
  class OwnedObjectBorrow
    attr_reader :method, :report
    def initialize(method, methods)
      @method = Marshal.load(Marshal.dump(method))
      @report = {elided: [], rejected: []}
      @safe = methods.each_index.select do |i|
        body = methods[i]
        !body[:block_parameter] && !contains_closure?(body[:body])
      end
      @mask = @safe.sum { |i| 1 << i }
      @selectors = @safe.map { |i| methods[i][:name].split('#', 2).last }.uniq
      @method[:body] = transform(@method[:body])
    end
    def contains_closure?(value)
      case value
      when Hash then value[:op] == 'closure' || value.values.any? { |v| contains_closure?(v) }
      when Array then value.any? { |v| contains_closure?(v) }
      else false
      end
    end
    def transform(value)
      case value
      when Hash
        return value if value[:op] == 'closure'
        result = value.to_h { |key, child| [key, transform(child)] }
        block = value[:block]
        if value[:op] == 'ruby_send' && block && block[:op] == 'closure' && block[:lambda] == false
          if @selectors.include?(value[:name]) && !contains_closure?(block[:body])
            result[:borrow_block] = true
            result[:borrow_bodies] = @mask
            @report[:elided] << {name: "#{value[:name]}@#{value[:line]}", kind: 'receiver_block',
                                line: value[:line], guard: 'current selected body is reviewed nonretaining',
                                fallback: 'shared heap cells and lexical-self closure'}
          else
            @report[:rejected] << {name: "#{value[:name]}@#{value[:line]}",
                                  reason: contains_closure?(block[:body]) ? 'nested closure in passed block' : 'no reviewed nonretaining body for selector'}
          end
        end
        result
      when Array then value.map { |child| transform(child) }
      else value
      end
    end
  end
end
