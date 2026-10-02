def identity(value)
  value
end

def evaluate_left_first(left, right)
  left + (left = right)
end

def chained(left, right)
  first = left + right
  first + 1
end

def retain(left, right)
  first = left + right
  first + (left + right)
end

def conditional_local(flag)
  if flag
    value = 7
  end
  value
end

def truth(flag)
  if flag
    true
  else
    false
  end
end

def loop_result(limit)
  index = 0
  while index < limit
    index = index + 1
  end
end

def compare(left, right)
  if left <= right
    if left == right
      1
    else
      2
    end
  else
    if left >= right
      if left > right
        3
      else
        4
      end
    else
      5
    end
  end
end

def boolean_local(value)
  positive = value > 0
  positive
end

def nil_local
  value = nil
  value
end

def change_type(value)
  value = false
  if value
    1
  else
    2
  end
end

def maybe_assigned(limit)
  index = 0
  while index < limit
    created = index + 1
    index = index + 1
  end
  created
end

def nested_loop(rows, columns)
  total = 0
  outer = 0
  while outer < rows
    inner = 0
    while inner < columns
      total = total + inner
      inner = inner + 1
    end
    outer = outer + 1
  end
  total
end

def right_join(first, second, third)
  first + (second + third)
end

def reassigned_join(first, second, third)
  first + (first = second) + third
end
