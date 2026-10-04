# frozen_string_literal: true
class SemanticFixture
  TOKEN = Object.new

  def step(value)
    value + 1
  end

  def chain(value)
    step(self.step(value)) * 2
  end

  def choose(condition, value)
    if condition
      value + 3
    else
      value - 2
    end
  end

  def branch(value)
    choose(value > 0, value)
  end

  def fold(seed = 7, count = 32)
    i = 0
    value = seed
    while i < count
      value = step(value)
      i = i + 1
    end
    value
  end

  def identity(value)
    value
  end

  def immediate(value)
    identity(nil)
    identity(value > 0)
  end

  def effect(callback, value)
    callback.call()
    chain(value)
  end

  def mutation(callback, value)
    @value = callback.call()
    chain(value)
  end

  def constant
    TOKEN
  end

  def keyword(receiver, value)
    receiver.accept(value, amount: 3)
  end

  def keyword_barrier(value)
    step(value: value)
  end

  def context
    Module.nesting
  end

  def escaped(value)
    "value=#{value}"
  end
end
