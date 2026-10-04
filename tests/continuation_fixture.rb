# frozen_string_literal: true
class ContinuationFixture
  def step(value)
    value + 1
  end

  def graph(callback, count)
    seed = callback.call()
    i = 0
    value = seed
    while i < count
      value = step(value)
      i = i + 1
    end
    value
  end

  def scalar(callback, count)
    seed = callback.call()
    value = seed + 2
    i = 0
    while i < count
      value = value + 1
      i = i + 1
    end
    value
  end

  def locals(callback, value)
    callback.call()
    old = value
    value = value + 1
    old + value
  end

  def branches(callback, condition, seed)
    callback.call()
    if condition > 0
      value = seed + 1
    else
      value = seed - 1
    end
    value * 2
  end

  def maybe_assigned(callback, count)
    callback.call()
    i = 0
    while i < count
      value = 3
      i = i + 1
    end
    value + 1
  end

  def predicate_assignment(callback, count)
    callback.call()
    i = 0
    while (limit = count) > i
      i = i + 1
    end
    limit + i
  end

  def ordered_arguments(callback, seed)
    callback.call()
    value = seed
    add(value, value = value + 1)
  end

  def add(left, right)
    left + right
  end

  def flag(callback, value)
    callback.call()
    step(value) > 0
  end

  def nothing(callback, count)
    callback.call()
    i = 0
    while i < count
      i = i + 1
    end
    nil
  end

  def heap_checkpoint(callback, value)
    alias_value = value
    seed = callback.call(alias_value)
    seed + 1
  end

  def heap_fallback(callback, value)
    alias_value = value
    callback.call(value)
    alias_value + alias_value
  end

  def rooted_heap(callback, factory)
    value = factory.make()
    callback.call()
    value + value
  end

  def mutation(callback, value)
    @observed = callback.call()
    value + 1
  end

  def escaped(callback, value)
    callback.call()
    "value=#{value}"
  end
end
