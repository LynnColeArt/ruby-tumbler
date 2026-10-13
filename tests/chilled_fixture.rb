class ChilledFixture
  def literal
    'small'
  end

  def long_literal
    'a somewhat longer literal to exercise shared string storage as well'
  end

  def binary
    "\xff\x00"
  end

  def unicode
    "\u{1f369}"
  end

  def mutate(suffix)
    value = 'small'
    value << suffix
    value
  end

  def mutate_argument(value, suffix)
    value << suffix
  end

  def repeat(count)
    '  ' * count
  end

  def indent
    '  ' * @indents
  end
end
