# frozen_string_literal: true
class StringSinkFixture
  def row(callback, output, left, right)
    callback.call(output, left)
    header = "[#{left}]"
    body = "(#{right})"
    combined = header + body
    output << combined
  end

  def snapshot(callback, output, input, suffix)
    saved = "[#{input}]"
    callback.call(output, input)
    header = "#{saved}"
    body = "(#{suffix})"
    output << header + body
  end

  def dead(callback, output, left, right)
    callback.call(output, left)
    discarded = left + right
    fragment = "[#{left}]"
    output << fragment
  end

  def alias_input(callback, output, right)
    callback.call(output, output)
    fragment = "[#{output}]"
    output << fragment + right
  end

  def visible(callback, output, input)
    output << '<'
    callback.call(output, input)
    fragment = "[#{input}]"
    output << fragment
  end

  def single(callback, output, input)
    callback.call(output, input)
    fragment = "[#{input}]"
    output << fragment
  end
end
