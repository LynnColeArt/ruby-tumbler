# frozen_string_literal: true

def view_rebind(source, offset, count)
  first = source.byteslice(offset, count)
  saved = first
  first = source.byteslice(0, 2)
  [saved, saved, first, saved.bytesize, first.bytesize]
end

def view_equal_distinct(source, offset, count)
  first = source.byteslice(offset, count)
  second = source.byteslice(offset, count)
  [first, second]
end

def view_byte(source, offset, count, position)
  window = source.byteslice(offset, count)
  window.getbyte(position)
end

def view_dead(source, offset, count)
  source.byteslice(offset, count)
  source.bytesize
end

def view_dead_arithmetic(source, offset, count, number)
  window = source.byteslice(offset, count)
  number * window.bytesize
  window.bytesize
end

def view_nested_output(source, offset, count)
  outer = source.byteslice(offset, count)
  inner = outer.byteslice(1, 3)
  [[outer, inner], [inner, outer], inner.bytesize]
end

def view_after_callback(source, offset, count)
  window = source.byteslice(offset, count)
  mutate_source(source)
  [window, window.bytesize, source]
end

def view_bad_loop(source, offset, count)
  window = source.byteslice(offset, count)
  length = window.bytesize
  index = 0
  total = 1
  while index < length
    total = total + window.getbyte(index)
    index = index + 1
  end
  total
end

def view_short_loop(source, offset, count)
  window = source.byteslice(offset, count)
  index = 0
  total = 0
  while index < 2
    total = total + window.getbyte(index)
    index = index + 1
  end
  total
end

def view_array_nil(source, offset, count)
  window = source.byteslice(offset, count)
  [window, nil]
end
