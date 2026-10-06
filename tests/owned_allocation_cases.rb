# frozen_string_literal: true
class OwnedRuntimeFixture
  def container_exact(value)
    [value, value, value]
  end
  def container_nested(value)
    [[value, value], {'key' => value}, [value]]
  end
  def container_grow(value, count)
    result = [value, value, value]
    cursor = 0
    while cursor < count
      result << value
      cursor = cursor + 1
    end
    result
  end
  def container_empty_grow(value, count)
    result = []
    cursor = 0
    while cursor < count
      result << value
      cursor = cursor + 1
    end
    result
  end
  def container_large(value)
    [value, value, value, value, value, value, value, value,
     value, value, value, value, value, value, value, value]
  end
  def container_large_grow(value)
    result = container_large(value)
    result << value
    result
  end
  def container_hash_grow(value)
    result = {0 => value, 1 => value, 2 => value, 3 => value}
    result[4] = value
    result[5] = value
    result
  end
  def container_alias(value, hook)
    result = container_large(value)
    alias_value = result
    result << value
    hook.call(result)
    result.clear
    result << alias_value
    result
  end
end
