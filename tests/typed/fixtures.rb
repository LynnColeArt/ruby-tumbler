# frozen_string_literal: true

def typed_boolean(value)
  typed_negative(value)
end

def typed_nil(value)
  typed_identity(nil)
end

def typed_pair(first, second)
  first * 10 + second
end

def typed_argument_order(value)
  typed_pair(value, value = value + 1)
end

def typed_false(value)
  typed_choose(typed_identity(false), value)
end

def typed_zero(value)
  typed_choose(typed_identity(0), value)
end

def typed_absent(value)
  typed_choose(typed_identity(nil), value)
end

def typed_loop_leaf(count)
  index = 0
  while index < count
    index = index + 1
  end
  index
end

def typed_shared_budget(count)
  typed_loop_leaf(count) + typed_loop_leaf(count)
end

def typed_recursive(count)
  if count < 1
    0
  else
    typed_recursive(count - 1)
  end
end

def typed_unknown(value)
  outside_unit(value)
end

def typed_union_leaf(value)
  if value < 0
    nil
  else
    value
  end
end

def typed_union(value)
  typed_union_leaf(value)
end

def typed_arity(value)
  typed_step(value, 1)
end

def typed_dead_argument(value)
  typed_pair(value * value, 0)
  1
end

def typed_in_branch(value)
  if value < 0
    typed_step(0 - value)
  else
    typed_step(value)
  end
end

def typed_signature(first, second, third)
  first
end

def typed_deep(value)
  typed_chain(value) + 1
end

def typed_branch_outer(value)
  typed_branch(value) + 1
end

def typed_constant()
  17
end

def typed_no_args()
  typed_constant() + typed_constant()
end
