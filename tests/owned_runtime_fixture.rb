# frozen_string_literal: true
class OwnedRuntimeFixture
  def step(value)
    value + 1
  end

  def alternate_step(value)
    value + 3
  end

  def sum(left, right)
    left + right
  end

  def difference(left, right)
    left - right
  end

  def product(left, right)
    left * right
  end

  def less(left, right)
    left < right
  end

  def equal(left, right)
    left == right
  end

  def first(left, right)
    left
  end

  def captured(value)
    first(value, value = 2)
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

  def decorate(value)
    '[' + value + ']'
  end

  def alternate_decorate(value)
    '{' + value + '}'
  end

  def render(value)
    'row:' + decorate(value) + "\n"
  end

  def render_size(value)
    render(value).bytesize
  end

  def after(callback, value)
    callback.call()
    render(value)
  end

  def arithmetic_after(callback, value)
    callback.call()
    chain(value)
  end

  def snapshot(callback, value)
    before = '[' + value + ']'
    callback.call(value)
    before + ':' + value
  end

  def short_circuit(callback, value)
    value && callback.call()
  end

  def short_or(callback, value)
    value || callback.call()
  end

  def literal
    'literal'
  end

  def recursive(value)
    if value > 0
      recursive(value - 1)
    else
      value
    end
  end
end
