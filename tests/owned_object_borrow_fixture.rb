# frozen_string_literal: true
class BorrowWorker
  def with(value)
    yield(value)
  end
  def twice(value)
    yield(value)
    yield(value + 1)
  end
  def keeper(value, &block)
    @kept = block
    yield(value)
  end
  def with_hook(value, hook)
    hook.call
    yield(value)
  end
  def keeping_hook(value, hook, &block)
    @kept = block
    hook.call
    yield(value)
  end
  def fail(value)
    yield(value)
    raise 'stop'
  end
  def each(value, &block)
    @kept = block
    block.call(value)
  end
  def iterator(value)
    self.each(value) { |item| yield(item) }
  end
  def wrong_arity(left, right)
    left + right
  end
  def kept
    @kept
  end
  def drop
    @kept = nil
  end
  private
  def secret(value)
    yield(value)
  end
end
class BorrowDerived < BorrowWorker
  def with(value)
    yield(value + 2)
  end
end
class BorrowKeeper < BorrowWorker
  def with(value, &block)
    @kept = block
    yield(value)
  end
end
class BorrowHarness
  def initialize
    @marker = 7
    @worker = BorrowWorker.new
  end
  def create
    BorrowWorker.new
  end
  def derived
    BorrowDerived.new
  end
  def keeper
    BorrowKeeper.new
  end
  def consume(worker, value, hook)
    total = value
    result = worker.with(value) { |item| total = total + item + @marker; hook.call; self }
    [total, result, self]
  end
  def escape(worker, value)
    total = value
    worker.with(value) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, self]
  end
  def shared(worker, value)
    total = value
    other = ->(amount) { total = total + amount; self }
    worker.with(value) { |item| total = total + item + @marker; self }
    total = total + 100
    [other, worker.kept, total]
  end
  def two_stage(worker, value, hook)
    total = value
    worker.with(value) { |item| total = total + item + @marker; self }
    hook.call
    worker.with(value) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, self]
  end
  def argument_change(worker, value, hook)
    total = value
    worker.with(hook.call) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, self]
  end
  def during(worker, value, hook)
    total = value
    worker.with_hook(value, hook) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, self]
  end
  def through_iterator(worker, value)
    total = value
    worker.iterator(value) { |item| total = total + item + @marker; self }
    total = total + 100
    [total, worker.kept, self]
  end
  def ephemeral(value, hook)
    total = value
    BorrowWorker.new.with(value) { |item| total = total + item + @marker; hook.call; self }
    total
  end
  def cleanup(worker, value, hook)
    total = value
    begin
      worker.with(value) { |item| hook.call; total = total + item + @marker }
    ensure
      worker.drop
    end
    total
  end
  def kept(worker)
    worker.kept
  end
  def invoke(callback, value)
    callback.call(value)
  end
  def first(array)
    array[0]
  end
  def second(array)
    array[1]
  end
  def drop(worker)
    worker.drop
  end
  def private_call(worker, value)
    worker.secret(value) { |item| item + @marker }
  end
  def small(value)
    total = value
    @worker.with(value) { |item| total = total + item + @marker }
    total
  end
  def write(output, source)
    output.clear
    @worker.with(source) { |chunk| output << chunk; output << chunk }
    output.bytesize
  end
  def failure(value)
    total = value
    begin
      @worker.fail(value) { |item| total = total + item + @marker }
    rescue RuntimeError
      total = total + 1
    ensure
      @worker.drop
    end
    total
  end
end
