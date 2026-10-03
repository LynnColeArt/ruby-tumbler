# frozen_string_literal: true

def scalar_rebind(value, adjustment)
  fragment = "[#{value}]"
  length = fragment.bytesize
  saved = length
  length = length + adjustment
  length * 2 - saved
end

def scalar_two_queries(left, right)
  first = "[#{left}]"
  second = "[#{right}]"
  a = first.bytesize
  b = second.bytesize
  a + b
end

def scalar_alias(value)
  fragment = "[#{value}]"
  saved = fragment
  length = saved.bytesize
  length == fragment.bytesize
end

def scalar_less(value, threshold)
  fragment = "[#{value}]"
  fragment.bytesize < threshold
end

def scalar_less_equal(value, threshold)
  fragment = "[#{value}]"
  fragment.bytesize <= threshold
end

def scalar_overflow(value)
  fragment = "[#{value}]"
  fragment.bytesize * 4611686018427387903
end

def scalar_machine_overflow(value)
  fragment = "[#{value}]"
  length = fragment.bytesize
  large = length * 2305843009213693951
  large * 4
end

def scalar_dead_overflow(value, adjustment)
  fragment = "[#{value}]"
  unused = fragment.bytesize * adjustment
  fragment.bytesize == 2
end

def scalar_dead_string(value, output)
  unused = "[#{value}]"
  fragment = "[#{output}]"
  length = fragment.bytesize
  length + 1
end

def scalar_branch(value, threshold)
  fragment = "[#{value}]"
  length = fragment.bytesize
  if length > threshold
    length * 2
  else
    length - 1
  end
end

def scalar_truth(value)
  fragment = "#{value}"
  length = fragment.bytesize
  if length
    length + 1
  else
    99
  end
end

def scalar_branch_overflow(value, threshold)
  fragment = "[#{value}]"
  length = fragment.bytesize
  if length > threshold
    length * 4611686018427387903
  else
    length + 1
  end
end

def scalar_nested_branch(value, threshold)
  fragment = "[#{value}]"
  length = fragment.bytesize
  if length >= threshold
    if length == threshold
      length + 1
    else
      length * 2
    end
  else
    length - 1
  end
end

def scalar_branch_shared(value, adjustment)
  fragment = "[#{value}]"
  length = fragment.bytesize
  branch = if length > 4
    length + adjustment
  else
    length + adjustment
  end
  branch + length
end

def scalar_lazy_input(value, adjustment)
  fragment = "[#{value}]"
  length = fragment.bytesize
  chosen = if length > 4
    length + adjustment
  else
    length - 1
  end
  chosen + adjustment
end

def scalar_unused_query(value, other)
  fragment = "[#{value}]"
  length = fragment.bytesize
  if length > 4
    length
  else
    other.bytesize
  end
end

def scalar_bad_literal(value)
  fragment = "\xFF" + value
  length = fragment.bytesize
  length + 1
end

def scalar_nil(value)
  fragment = "[#{value}]"
  unused = fragment.bytesize
  if nil
    nil
  else
    nil
  end
end

def scalar_mixed_branch(value)
  fragment = "[#{value}]"
  length = fragment.bytesize
  if length > 3
    length
  else
    nil
  end
end

def scalar_constructing_branch(value)
  fragment = "[#{value}]"
  length = fragment.bytesize
  if length > 3
    "<#{value}>".bytesize
  else
    length
  end
end

def scalar_loop(value)
  fragment = "[#{value}]"
  length = fragment.bytesize
  while length > 3
    length = length - 1
  end
  length
end

def scalar_nested_write(value)
  fragment = "[#{value}]"
  length = fragment.bytesize
  length + (length = 1)
end

def scalar_query_stringify(value)
  fragment = "[#{value}]"
  length = fragment.bytesize
  "#{length}"
end
