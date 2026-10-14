# frozen_string_literal: true
module Tumbler
  module VMBody
    module_function
    # Nested block ISeqs retain load paths even when instruction bodies match.
    # Ignore only these two metadata fields. __FILE__ instructions, source lines,
    # locals, argument/catch tables and every opcode/operand remain checked.
    def canonical(value)
      case value
      when Array
        # Literal payloads are data, even if an application constructs an Array
        # that resembles the ISeq format. Never rewrite a literal operand.
        return value if %i[putobject duparray duphash].include?(value[0])
        nested = value.length >= 14 && value[0] == 'YARVInstructionSequence/SimpleDataFormat' &&
          value[4].is_a?(Hash) && value[9].is_a?(Symbol)
        value.each_with_index.map { |child, index| nested && [6, 7].include?(index) ? nil : canonical(child) }
      when Hash then value.to_h { |key, child| [key, canonical(child)] }
      else value
      end
    end
  end
end
