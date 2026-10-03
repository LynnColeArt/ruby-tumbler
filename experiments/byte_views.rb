# frozen_string_literal: true

def window_length(source, offset, count)
  window = source.byteslice(offset, count)
  window.bytesize
end

def window_sum(source, offset, count)
  window = source.byteslice(offset, count)
  length = window.bytesize
  index = 0
  total = 0
  while index < length
    total = total + window.getbyte(index)
    index = index + 1
  end
  total
end

def window_nested_length(source, offset, count)
  outer = source.byteslice(offset, count)
  inner = outer.byteslice(1, 64)
  inner.bytesize
end

def window_alias(source, offset, count)
  window = source.byteslice(offset, count)
  saved = window
  length = window.bytesize
  [window, saved, length]
end

def window_copy(source, offset, count)
  window = source.byteslice(offset, count)
  window
end

def window_repeated_sum(source, offset, count)
  window = source.byteslice(offset, count)
  length = window.bytesize
  index = 0
  total = 0
  while index < length
    total = total + window.getbyte(index)
    index = index + 1
  end
  saved = total
  index = 0
  total = 0
  while index < length
    total = total + window.getbyte(index)
    index = index + 1
  end
  total + saved
end
