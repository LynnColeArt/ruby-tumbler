# frozen_string_literal: true
class OwnedRuntimeFixture
  def checkpoint_dead(value, hook)
    forgotten = [value + value]
    forgotten = nil
    hook.call(nil)
    'done'
  end
  def checkpoint_rescue(value, hook, fail)
    survivor = value + value
    begin
      hook.call(nil)
      raise RuntimeError if fail
      survivor = nil
    rescue RuntimeError
      hook.call(nil)
      survivor
    ensure
      hook.call(nil)
    end
  end
  def checkpoint_binding(value, hook)
    shared = value + value
    synchronous(value) do |item|
      shared = item + item
      hook.call(nil)
      shared
    end
    hook.call(nil)
    shared
  end
  def checkpoint_loop(value, count, hook)
    result = []
    cursor = 0
    while cursor < count
      item = value + value
      if cursor == 1
        result << item
      end
      hook.call(nil)
      cursor = cursor + 1
    end
    result
  end
end
