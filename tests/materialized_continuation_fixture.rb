# frozen_string_literal: true
class MaterializedContinuationFixture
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
  def page(callback, left, right)
    callback.call(left)
    header = "[#{left}]"
    body = "(#{right})"
    header + body
  end

  def snapshot_page(callback, input, suffix)
    saved = "[#{input}]"
    callback.call(input)
    header = "#{saved}"
    body = "(#{suffix})"
    header + body
  end

  def dead_page(callback, left, right)
    callback.call(left)
    discarded = left + right
    header = "[#{left}]"
    body = "(#{left})"
    header + body
  end

  def identity(callback, input)
    callback.call(input)
    input
  end

  def rooted_page(callback, factory, suffix)
    saved = factory.make()
    callback.call()
    header = "[#{saved}]"
    body = "(#{suffix})"
    header + body
  end
end
