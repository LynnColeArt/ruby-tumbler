# frozen_string_literal: true
class DispatchFixture
  TOKEN = :lexical
  def explicit(receiver, value)
    receiver.accept(value)
  end
  def implicit(value)
    accept(value)
  end
  def literal_self(value)
    self.accept(value)
  end
  def bare_missing
    nonexistent
  end
  def call_missing
    nonexistent()
  end
  def external_missing(receiver, value)
    receiver.nonexistent(value, amount: 3)
  end
  def keyword(receiver, value)
    receiver.accept(value, amount: 3)
  end
  def mixed(receiver, value)
    receiver.accept({amount: 7}, amount: value)
  end
  def zero(receiver)
    receiver.accept()
  end
  def ordered(receiver)
    receiver.accept(receiver.first(), amount: receiver.second())
  end
  def nesting
    Module.nesting
  end
  def evaluate(receiver)
    receiver.instance_eval("TOKEN")
  end
  def accept(value = nil, amount = nil)
    value
  end
end
