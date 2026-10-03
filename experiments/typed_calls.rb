# frozen_string_literal: true

def typed_step(value)
  value * 3 + 1
end

def typed_chain(value)
  first = typed_step(value)
  second = typed_step(first)
  second - 2
end

def flat_chain(value)
  first = value * 3 + 1
  second = first * 3 + 1
  second - 2
end

def typed_negative(value)
  value < 0
end

def typed_choose(flag, value)
  if flag
    0 - value
  else
    value + 1
  end
end

def typed_branch(value)
  typed_choose(typed_negative(value), value)
end

def flat_branch(value)
  if value < 0
    0 - value
  else
    value + 1
  end
end

def typed_mix(value, increment)
  next_value = value + increment
  if next_value > 255
    next_value - 256
  else
    next_value
  end
end

def typed_fold(seed, count)
  state = seed
  index = 0
  while index < count
    state = typed_mix(state, 17)
    index = index + 1
  end
  state
end

def flat_fold(seed, count)
  state = seed
  index = 0
  while index < count
    next_value = state + 17
    if next_value > 255
      state = next_value - 256
    else
      state = next_value
    end
    index = index + 1
  end
  state
end

def typed_identity(value)
  value
end

def typed_polymorphic(value)
  number = typed_identity(value)
  flag = typed_identity(value < 0)
  absent = typed_identity(nil)
  if absent
    999
  else
    if flag
      0 - number
    else
      number
    end
  end
end
