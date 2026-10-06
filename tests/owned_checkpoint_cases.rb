# frozen_string_literal: true
class OwnedRuntimeFixture
  def checkpoint_transition(value, hook, choose)
    survivor = 0
    if choose
      survivor = value + value
    end
    hook.call(nil)
    survivor
  end
  def checkpoint_recolor(value, hook, count)
    result = []
    cursor = 0
    survivor = nil
    while cursor < count
      survivor = cursor
      if cursor == 1
        survivor = value + value
      end
      hook.call(nil)
      result << survivor
      cursor = cursor + 1
    end
    result
  end
  def checkpoint_cache_join(value, hook, choose)
    left = value + value
    right = value + 'r'
    if choose
      hook.call(left)
    else
      hook.call(right)
    end
    hook.call(nil)
    [left, right]
  end
  def checkpoint_exception_transition(value, hook, choose)
    survivor = value + value
    begin
      if choose
        survivor = 0
      end
      hook.call(nil)
      raise RuntimeError
    rescue RuntimeError
      hook.call(nil)
      survivor
    ensure
      hook.call(nil)
    end
  end
end
