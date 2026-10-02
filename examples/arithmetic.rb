def sum_to(limit)
  total = 0
  index = 0
  while index < limit
    total = total + index
    index = index + 1
  end
  total
end

def branch(value)
  if value < 0
    0 - value
  else
    value + 1
  end
end

def add(left, right)
  left + right
end

def multiply(left, right)
  left * right
end
