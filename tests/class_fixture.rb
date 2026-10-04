# frozen_string_literal: true
class ClassFixture
  TOKEN = Object.new
  def initialize(value = nil)
    @value = value
  end
  def set_read(value)
    @value = value
    @value
  end
  def constant_value
    TOKEN
  end
  def forward(receiver, value)
    receiver.receive(value, amount: 3)
  end
  def positional_hash(receiver)
    receiver.options({amount: 3})
  end
  def ordered(receiver)
    receiver.receive(@value = receiver.next_value(), amount: @value)
  end
  def and_value(value)
    value && @value
  end
  def or_value(value)
    value || @value
  end
  def self_private
    self.secret()
  end
  def implicit_private
    secret()
  end
  def external_private(receiver)
    receiver.secret()
  end
  def external_protected(receiver)
    receiver.protected_value()
  end
  def literal
    "stable"
  end
  def loop_until(count)
    i = 0
    while i < count
      i = i + 1
    end
    i
  end
  def fallback(array)
    array.map { |value| value * 2 }
  end
  def frame_fallback
    block_given?
  end
  def assignment_fallback(receiver, value)
    receiver.value = value
  end
  def symbol_fallback
    :"\0"
  end
  def indirect_frame_fallback
    send(:block_given?)
  end
  def regexp_fallback(value, pattern)
    value.match(pattern)
    Regexp.last_match
  end
  def destructured_fallback((left, right))
    [left, right]
  end
  protected
  def protected_value
    @value
  end
  private
  def secret
    @value
  end
end
