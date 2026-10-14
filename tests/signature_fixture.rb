# frozen_string_literal: true
class SignatureFixture
  def keyword(a, b = 3, required:, amount: 4, flag: false)
    [a, b, required, amount, flag]
  end
  def ordered(a, optional: nil, required:)
    [a, optional, required]
  end
  def only_keywords(optional: true, first:, second:, amount: -3)
    [optional, first, second, amount]
  end
  def block_value(&block)
    block
  end
  def forwarded(receiver, value, amount: 7, &block)
    receiver.receive(value, amount: amount, &block)
  end
  def forwarded_expression(receiver, value)
    receiver.receive(value, &receiver.block())
  end
  def body_effect(receiver, value: nil, &block)
    @seen = receiver.touch(value)
    receiver.receive(@seen, &block)
  end
  def predicate(args, ignored: nil, &block)
    args.reject { |a| a.is_a?(String) }
  end
  def initialize(&block)
    @value = nil
    @state = {}
    block.call(self) if block
  end
  def bad_default(value: Object.new)
    value
  end
  def bad_rest(**values)
    values
  end
  def bad_anonymous(&)
    receiver(&)
  end
  def bad_frame(&block)
    block_given?
  end
end
