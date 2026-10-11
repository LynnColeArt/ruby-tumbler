# frozen_string_literal: true
class Counter
  def initialize(value = 0)
    @value = value
  end
  def value
    @value
  end
  def alternate
    @value + 100
  end
  def +(amount)
    @value + amount
  end
  def nested_math(amount)
    (@value + amount) * (amount - 2)
  end
  def roundtrip(amount)
    (@value + amount) - amount
  end
  def add(amount)
    @value = @value + amount
  end
  def peer(value)
    @peer = value
  end
  def other
    @peer
  end
  def self_array(value)
    [self, value]
  end
  def closure
    ->(amount) { @value = @value + amount; self }
  end
  def with(value)
    yield(value)
  end
  def private_call
    secret
  end
  def self_private_call
    self.secret
  end
  def explicit_private_call(other)
    other.secret
  end
  private
  def secret
    @value + 7
  end
end
class DoubleCounter < Counter
  def value
    @value * 2
  end
  def add(amount)
    @value = @value + amount * 2
  end
end
class YieldCounter < Counter
  def initialize(value)
    @value = yield(value)
  end
end
class EmptyCounter
end
class ObjectHarness
  def initialize
    @marker = 9
  end
  def marker
    @marker
  end
  def identity(value)
    value
  end
  def formula(a, b, c)
    (a + b) * (b - c)
  end
  def compare(a, b)
    (a + 1) <= (b * 2)
  end
  def create(value)
    Counter.new(value)
  end
  def derived(value)
    DoubleCounter.new(value)
  end
  def read(object)
    object.value
  end
  def bump(object, value)
    object.add(value)
  end
  def link(object, other)
    object.peer(other)
  end
  def other(object)
    object.other
  end
  def callback(object)
    object.closure
  end
  def invoke(callback, value)
    callback.call(value)
  end
  def freeze_object(object)
    object.freeze
  end
  def same(left, right)
    left.equal?(right)
  end
  def private_call(object)
    object.private_call
  end
  def self_private_call(object)
    object.self_private_call
  end
  def explicit_private_call(object, other)
    object.explicit_private_call(other)
  end
  def missing(object)
    object.value
  end
  def construct(value)
    object = DoubleCounter.new(value)
    object.add(3)
    object.value
  end
  def nested(left, right)
    left.with(3) { |value| right.add(value); left.value }
  end
  def unwind(left, right)
    begin
      left.with(3) { |value| right.add(value); raise 'stop' }
    rescue RuntimeError
      left.add(1)
    ensure
      left.peer(right)
    end
    left.value + right.value
  end
  def frozen_object(value)
    value.frozen?
  end
  def class_value
    Counter
  end
  def same_class(value)
    value.equal?(Counter)
  end
  def class_name(value)
    value.to_s
  end
  def fresh_self(value)
    Counter.new(value).self_array(value)
  end
  def build_yield(value)
    YieldCounter.new(value) { |item| item + @marker }
  end
  def default_constructor
    Counter.new
  end
  def empty_constructor
    EmptyCounter.new
  end
  def invalid_constructor(left, right)
    Counter.new(left.add(1), right.add(2))
  end
  def reinitialize(object, value)
    object.initialize(value)
  end
  def between(object, hook)
    before = object.value
    hook.call
    [before, object.value, self]
  end
  def benchmark_mono(value, count)
    object = Counter.new(value)
    loop_dispatch(object, count)
  end
  def benchmark_poly(value, count)
    left = Counter.new(value)
    right = DoubleCounter.new(value)
    loop_polymorphic(left, right, count)
  end
  def loop_dispatch(object, count)
    i = 0
    value = 0
    while i < count
      value = object.value
      i = i + 1
    end
    value
  end
  def loop_polymorphic(left, right, count)
    i = 0
    total = 0
    while i < count
      total = total + left.value + right.value
      i = i + 1
    end
    total
  end
end
