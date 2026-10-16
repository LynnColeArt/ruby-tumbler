# frozen_string_literal: true
class BlockDispatchFixture
  def implicit(value, amount: 5, &block)
    receive(value, amount: amount, &block)
  end
  def self_call(value, amount: 5, &block)
    self.receive(value, amount: amount, &block)
  end
  def explicit(receiver, value, amount: 5, &block)
    receiver.receive(value, amount: amount, &block)
  end
  def plain(value, &block)
    receive(value, &block)
  end
  def conversion(receiver, value)
    receiver.receive(value, &receiver.block())
  end
  def ordered(callback, &block)
    callback.target().receive(callback.value(), amount: callback.amount(), &block)
  end
  def context(receiver, &block)
    receiver.instance_eval(&block)
  end
end
