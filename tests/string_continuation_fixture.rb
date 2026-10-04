# frozen_string_literal: true
class StringContinuationFixture
  def live(callback, left, right)
    callback.call(left)
    header = "[#{left}]"
    body = "(#{right})"
    output = header + body
    length = output.bytesize
    length * 2
  end

  def snapshot(callback, input, suffix)
    saved = "[#{input}]"
    callback.call(input)
    output = saved + suffix
    output.bytesize
  end

  def aliases(callback, input, suffix)
    callback.call(input)
    first = "[#{input}]"
    old = first
    first = "(#{suffix})"
    old.bytesize + first.bytesize
  end

  def overflow(callback, input, scale)
    callback.call(input)
    fragment = "[#{input}]"
    length = fragment.bytesize
    length * scale
  end

  def dead(callback, left, right)
    callback.call(left)
    discarded = left + right
    "[#{left}]".bytesize
  end

  def escaping(callback, input, suffix)
    callback.call(input)
    saved = "[#{input}]"
    saved + suffix
  end

  def rooted(callback, factory, suffix)
    saved = factory.make()
    callback.call()
    output = saved + suffix
    output.bytesize
  end
end
