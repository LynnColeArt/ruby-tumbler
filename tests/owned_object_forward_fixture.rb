# frozen_string_literal: true
class ForwardWorker
  def leaf(value)
    yield(value)
  end
  def middle(value, &block)
    self.leaf(value, &block)
  end
  def outer(value, hook, &block)
    hook.call
    self.middle(value, &block)
  end
  def repeat(value, hook, &block)
    self.leaf(value, &block)
    hook.call
    self.leaf(value + 1, &block)
    self.leaf(value + 2, &block)
  end
  def recursive(value, &block)
    if value > 0
      self.recursive(value - 1, &block)
    else
      yield(value)
    end
  end
  def retaining(value, &block)
    @kept = block
    yield(value)
  end
  def observing(value, &block)
    @same = @kept.equal?(block)
    @kept = block
    yield(value)
  end
  def exposing(value, &block)
    block
  end
  def aliasing(value, &block)
    other = block
    self.leaf(value, &other)
  end
  def assigning(value, &block)
    block = nil
    value
  end
  def calling(value, &block)
    block.call(value)
  end
  def capturing(value, &block)
    @kept = ->(item) { block.call(item) }
    yield(value)
  end
  def argument_effect(value, hook, &block)
    self.leaf(hook.call, &block)
  end
  def failing(value, &block)
    self.middle(value, &block)
    raise 'stop'
  end
  def forced(value, &block)
    @kept = block
    self.leaf(value, &block)
    self.leaf(value, &block)
  end
  def conditional(value, &block)
    if value < 0
      @kept = block
    end
    self.leaf(value, &block)
    self.leaf(value, &block)
  end
  def discarded(value, &block)
    if value > 0
      block
    end
    while value < 0
      block
      value = 0
    end
    begin
      block
    ensure
      block
    end
    block
    self.leaf(value, &block)
    self.leaf(value, &block)
  end
  def kept
    @kept
  end
  def same
    @same
  end
  def drop
    @kept = nil
    @same = nil
  end
  def wrong_arity(left, right)
    left + right
  end
end
class ForwardDerived < ForwardWorker
  def leaf(value)
    yield(value + 2)
  end
end
class ForwardKeeper < ForwardWorker
  def leaf(value, &block)
    @kept = block
    yield(value)
  end
end
class ForwardHarness
  def initialize
    @marker = 7
    @worker = ForwardWorker.new
  end
  def create
    ForwardWorker.new
  end
  def derived
    ForwardDerived.new
  end
  def keeper
    ForwardKeeper.new
  end
  def chain(worker, value, hook)
    total = value
    worker.outer(value, hook) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, self]
  end
  def repeated(worker, value, hook)
    total = value
    worker.repeat(value, hook) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, worker.same]
  end
  def argument(worker, value, hook)
    total = value
    worker.argument_effect(value, hook) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, self]
  end
  def recursive(worker, value)
    total = value
    worker.recursive(value) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, self]
  end
  def shared(worker, value, hook)
    total = value
    other = ->(item) { total = total + item; self }
    worker.outer(value, hook) { |item| total = total + item + @marker; self }
    total = total + 100
    [other, worker.kept, total]
  end
  def inspect_block(worker, value)
    worker.exposing(value) { |item| item + @marker }
  end
  def explicit(worker, value, hook)
    total = value
    callback = ->(item) { total = total + item + @marker; self }
    worker.repeat(value, hook, &callback)
    [total, worker.kept.equal?(callback), worker.same]
  end
  def first(array)
    array[0]
  end
  def second(array)
    array[1]
  end
  def invoke(block, value)
    block.call(value)
  end
  def drop(worker)
    worker.drop
  end
  def small(value)
    total = value
    @worker.middle(value) { |item| total = total + item + @marker }
    total
  end
  def write(output, source)
    output.clear
    @worker.middle(source) { |chunk| output << chunk; output << chunk }
    output.bytesize
  end
  def failure(value)
    total = value
    begin
      @worker.failing(value) { |item| total = total + item + @marker }
    rescue RuntimeError
      total = total + 1
    ensure
      @worker.drop
    end
    total
  end
end
