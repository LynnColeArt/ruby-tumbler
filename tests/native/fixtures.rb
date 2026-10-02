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
