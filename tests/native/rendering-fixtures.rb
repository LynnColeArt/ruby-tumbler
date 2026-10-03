# frozen_string_literal: true

def only_interpolate(value)
  "#{value}"
end

def two_interpolate(first, second)
  "#{first}#{second}"
end

def interpolate_assignment(value)
  "#{value}#{value = 'new'}#{value}"
end

def interpolate_loop(value, limit)
  index = 0
  result = ''
  while index < limit
    result = "[#{value}]"
    index = index + 1
  end
  result
end

def frozen_text
  "é\0世界\n"
end

def frozen_text_again
  "é\0世界\n"
end

def literal_branch(value)
  if value
    'yes'
  else
    'no'
  end
end

def static_interpolation
  "#{'a'}#{'b'}"
end

def empty_interpolation
  "#{}"
end

def heredoc_interpolation(value)
  <<~HTML
    <p>#{value}</p>
  HTML
end
