# frozen_string_literal: true
# Independent names, length rather than size, and an escaping-object control.
class RenamedConsumption
  def coating(word)
    '[' + word + ']'
  end

  def build(word)
    [201, {'x-count' => 'unused'.bytesize.to_s}, [word, coating(word)]]
  end

  def tally(packet, cap)
    entries = packet[2]
    cursor = 0
    amount = 0
    while cursor < entries.length && cursor < cap
      amount = amount + entries[cursor].bytesize
      cursor = cursor + 1
    end
    amount
  end

  def end_to_end(word, cap)
    tally(build(word), cap)
  end

  def escaping(word, index)
    build(word)[2][index]
  end

  def effectful(packet, cap, hook)
    entries = packet[2]
    cursor = 0
    amount = 0
    while cursor < entries.length && cursor < cap
      hook.call()
      amount = amount + entries[cursor].bytesize
      cursor = cursor + 1
    end
    amount
  end
end
