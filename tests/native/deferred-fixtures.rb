# frozen_string_literal: true

def reuse_fragment(value)
  fragment = "<p>#{value}</p>"
  saved = fragment
  saved + fragment
end

def rebind_fragment(value)
  before = "[#{value}]"
  saved = before
  value = 'new'
  after = "[#{value}]"
  saved + after
end

def discarded_fragment(value, output)
  unused = "<p>#{value}</p>"
  "[#{output}]"
end

def discarded_plus(left, right, output)
  unused = left + right
  "[#{output}]"
end

def return_fragment(value)
  first = "[#{value}]"
  unused = first + '!'
  first
end

def return_borrowed(value)
  first = "[#{value}]"
  second = first + '!'
  value
end

def return_frozen_literal(value)
  first = "[#{value}]"
  second = first + '!'
  'fixed'
end

def parameter_alias(value, other)
  saved = value
  value = other
  first = "[#{saved}]"
  second = "[#{value}]"
  first + second
end

def deferred_coercion(prefix, converted, tail)
  first = prefix + converted
  second = tail + '!'
  first + second
end

def reassigned_unused(value, other)
  unused = "<p>#{value}</p>"
  unused = "<p>#{other}</p>"
  unused
end

def deferred_branch(value, condition)
  first = "[#{value}]"
  if condition
    first + '!'
  else
    first
  end
end

def nested_string_write(value)
  first = "[#{value}]"
  second = "[#{value = 'new'}]"
  first + second
end

def uninitialized_string(value)
  if false
    later = value
  end
  first = "[#{later}]"
  later = value
  first + "[#{later}]"
end

def too_many_pieces(value)
  first = "[#{value}]"
  twice = first + first
  four = twice + twice
  eight = four + four
  eight
end

def ignored_argument(title, text, unused)
  saved = unused
  header = "<h1>#{title}</h1>"
  body = "<p>#{text}</p>"
  header + body
end
