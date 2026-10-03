# frozen_string_literal: true

def alias_bytesize(value)
  fragment = "[#{value}]"
  saved = fragment
  value = 'new'
  unused = "[#{value}]"
  (saved.bytesize())
end

def discarded_bytesize(value, output)
  unused = "[#{value}]"
  "[#{output}]".bytesize
end

def discarded_plus_bytesize(left, right, output)
  unused = left + right
  "[#{output}]".bytesize
end

def inline_plus_bytesize(left, right)
  (left + right).bytesize
end

def direct_bytesize(value)
  value.bytesize
end

def literal_bytesize
  '世界'.bytesize
end

def nonterminal_bytesize(value)
  fragment = "[#{value}]"
  length = fragment.bytesize
  length + 1
end

def conditional_bytesize(value, condition)
  fragment = "[#{value}]"
  if condition
    fragment.bytesize
  else
    0
  end
end

def written_bytesize(value)
  fragment = "[#{value}]"
  length = fragment.bytesize
end
