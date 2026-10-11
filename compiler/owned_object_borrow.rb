# frozen_string_literal: true

module Tumbler
  # Incoming handles may only be read directly in forwarding position. Every
  # method entry checks the selected body before exposing a borrowed handle.
  # Object-mode each can be overridden, so iterator closures are excluded.
  # Guards select from current body IDs, never a profiled receiver class.
  class OwnedObjectBorrow
    attr_reader :method, :report, :mask
    def initialize(method, methods)
      @method = Marshal.load(Marshal.dump(method))
      @report = {elided: [], rejected: []}
      @safe = methods.each_index.select do |i|
        body = methods[i]
        !contains_closure?(body[:body]) && self.class.forwarding_only?(body[:body], body[:block_parameter])
      end
      @mask = @safe.sum { |i| 1 << i }
      @selectors = @safe.map { |i| methods[i][:name].split('#', 2).last }.uniq
      @method[:body] = transform(@method[:body])
    end
    # No aliases, writes, identity inspection, argument passing, or publication
    # of the incoming handle. A forwarded callee may still retain: that is a
    # runtime dependency, checked at its actual entry after argument effects.
    def self.forwarding_only?(value, parameter)
      return true unless parameter
      case value
      when Hash
        return false if %w[read write].include?(value[:op]) && value[:name] == parameter
        value.all? do |key, child|
          if value[:op] == 'ruby_send' && key == :block && child && child[:op] == 'read' && child[:name] == parameter && child.fetch(:depth, 0).zero?
            true
          else
            forwarding_only?(child, parameter)
          end
        end
      when Array then value.all? { |child| forwarding_only?(child, parameter) }
      else true
      end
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
                                line: value[:line], guard: 'current body only yields or forwards; inner entries revalidate',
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
