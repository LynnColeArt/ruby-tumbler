# frozen_string_literal: true
class RootsFixture
  def hold(receiver)
    value = receiver.build()
    receiver.observe(value)
    receiver.pause()
    value
  end
  def nested(receiver, depth)
    value = receiver.build()
    if depth > 0
      child = self.nested(receiver, depth - 1)
      [value, child]
    else
      receiver.collect()
      value
    end
  end
end
