# frozen_string_literal: true

def call_leaf(value)
  "[#{value}]"
end

def call_middle(value)
  fragment = call_leaf(value)
  fragment.bytesize + 1
end

def call_nested(value)
  length = call_middle(value)
  length * 2
end

def call_alias(value, other)
  first = call_leaf(value)
  saved = first
  first = call_leaf(other)
  length = saved.bytesize + first.bytesize
  [saved, first, length, saved]
end

def call_borrowed(value, other)
  fragment = call_leaf(other)
  length = fragment.bytesize
  [value, value, length]
end

def call_frozen(value)
  fragment = call_leaf(value)
  length = fragment.bytesize
  ["fixed", "fixed", length]
end

def call_dead(value, other)
  unused = call_leaf(value)
  fragment = call_leaf(other)
  fragment.bytesize
end

def call_branch(value, condition)
  if condition
    call_leaf(value).bytesize
  else
    1
  end
end

def call_bad_arity(value)
  call_leaf(value, value)
end

def call_recursive(value)
  if value > 0
    call_recursive(value - 1)
  else
    0
  end
end

def call_arguments(value)
  record_arguments(value, (value = 1), value)
end

def call_exception(value)
  fragment = call_leaf(value)
  failing_hook(fragment)
end

def call_self
  self
end

def call_empty_array
  []
end

def call_nested_array(value)
  [[value], [value]]
end

def call_overflow(value, adjustment)
  length = call_middle(value)
  length * adjustment
end

def call_graph(value, other)
  page = call_leaf(value)
  length = page.bytesize
  decimal = length.to_s
  headers = {"page" => page, "length" => decimal}
  [headers, headers, page, decimal, length.to_s]
end

def call_decimal(value, adjustment)
  length = call_leaf(value).bytesize
  [adjustment.to_s, length]
end

def call_dynamic_hash(value, other)
  page = call_leaf(value)
  {value => page, other => page.bytesize}
end

def call_hash_key(key, value)
  {key => "#{value}", key => value}
end

def call_dead_argument(value, number)
  length = call_leaf(value).bytesize
  call_ignore(value, number * length)
  length
end

def call_dead_array(value, number)
  length = call_leaf(value).bytesize
  [number * length]
  length
end

def call_dead_conversion(value, number)
  length = call_leaf(value).bytesize
  number.to_s
  length
end

def call_array_dag(value)
  page = call_leaf(value)
  length = page.bytesize
  a = [page, length]
  b = [a, a, a, a, a, a, a, a, a, a, a, a, a, a, a, a]
  c = [b, b, b, b, b, b, b, b, b, b, b, b, b, b, b, b]
  d = [c, c, c, c, c, c, c, c, c, c, c, c, c, c, c, c]
  [d, d]
end

def call_ignore(value, ignored)
  call_leaf(value)
end
