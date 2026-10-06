# frozen_string_literal: true
class OwnedRuntimeFixture
  def identity(value)
    value
  end
  def resource(chunks, events = nil)
    [0, events, chunks]
  end
  def each(resource, fail_at = -1, hook = nil)
    chunks = resource[2]
    raise RuntimeError if chunks == nil
    cursor = 0
    begin
      resource[1] << 'start' if resource[1]
      chunks.each do |chunk|
        raise RuntimeError if cursor == fail_at
        resource[1] << cursor if resource[1]
        yield chunk
        cursor = cursor + 1
        hook.call(chunk) if hook
      end
    ensure
      resource[1] << 'each-end' if resource[1]
    end
    self
  end
  def close(resource, fail = false)
    if resource[0] == 0
      resource[0] = 1
      resource[2] = nil
      resource[1] << 'close' if resource[1]
      raise ArgumentError if fail
    end
    nil
  end
  def keep(resource, fail = false)
    resource
  end
  def alternate_each(resource, fail_at = -1, hook = nil)
    yield 'changed'
    self
  end
  def serve(resource, destination, producer_fail = -1, consumer_fail = -1, close_fail = false, hook = nil)
    delivered = 0
    begin
      each(resource, producer_fail, hook) do |chunk|
        raise RuntimeError if delivered == consumer_fail
        destination << chunk
        delivered = delivered + 1
      end
    ensure
      close(resource, close_fail)
    end
    destination
  end
  def delivered(resource, &callback)
    begin
      each(resource, &callback)
    ensure
      close(resource)
    end
  end
  def observe(value, destination, producer_fail, consumer_fail, close_fail, hook)
    events = []
    body = resource([value, '', value], events)
    begin
      serve(body, destination, producer_fail, consumer_fail, close_fail, hook)
    rescue RuntimeError
      events << 'runtime-error'
    rescue ArgumentError
      events << 'close-error'
    rescue TypeError
      events << 'type-error'
    rescue FrozenError
      events << 'frozen-error'
    end
    [destination, events, body]
  end
  def retained(value)
    body = resource([value, '', value], [])
    received = []
    begin
      each(body) { |chunk| received << chunk }
    ensure
      close(body)
    end
    [received, body]
  end
  def zero
    yield
  end
  def many(value)
    yield value, 'extra'
  end
  def lenient(value)
    [zero { |item| item }, many(value) { |item| item }, many(value) { 'ignored' }]
  end
  def capture(&callback)
    callback
  end
  def forward(value, &callback)
    many(value, &callback)
  end
  def forwarded(value)
    forward(value) { |item| item }
  end
  def bad_forward(value)
    many(value, &value)
  end
  def stored(value)
    capture { |item| [value, item, block_given?] }
  end
  def invoke(callback, value)
    callback.call(value)
  end
  def lexical
    -> { yield 'lexical' }
  end
  def lexical_use
    callback = lexical { |item| item }
    callback.call
  end
  def given
    block_given?
  end
  def given_use
    [given, given { nil }]
  end
  def mutations(value, mode)
    chunks = [value, 'second']
    received = []
    chunks.each do |item|
      received << item
      if received.length == 1
        chunks << 'third' if mode == 1
        chunks.clear if mode == 2
        chunks[1] = 'changed' if mode == 3
      end
    end
    [chunks, received]
  end
  def local_reset(value)
    out = []
    [value, nil].each do |item; scratch|
      scratch = item if item
      out << scratch
    end
    out
  end
  def nested(value)
    out = []
    [value, value].each do |item|
      [item].each { |inner| out << inner }
    end
    out
  end
  def strict(value)
    callback = ->(item) { item }
    many(value, &callback)
  end
  def close_twice(value)
    body = resource([value], [])
    close(body)
    close(body)
    body
  end
  def reuse(value, destination, fail_at)
    destination.clear
    body = resource([value, '', value])
    begin
      serve(body, destination, fail_at)
    rescue RuntimeError
      destination << 'error'
    end
    destination
  end
  def at(array, index)
    array[index]
  end
  def count(value, repetitions)
    cursor = 0
    chunks = []
    while cursor < repetitions
      chunks << value
      cursor = cursor + 1
    end
    resource(chunks, [])
  end
  def bridge(resource, fail_at = -1)
    each(resource, fail_at) { |chunk| yield chunk }
  end
  # Interprocedural block lifetime controls.
  def synchronous(value)
    yield value
  end
  def keeper(value, &callback)
    callback
  end
  def retaining_each(resource, fail_at = -1, hook = nil, &callback)
    resource[1] << callback if resource[1]
    callback
  end
  def shared(value)
    binding = value
    result = synchronous(value) { |item| [binding, item] }
    binding = 'rebound'
    [result, binding]
  end
  def aliased(value)
    binding = value
    escaped = capture { |item| [binding, item] }
    synchronous(value) { |item| binding = item }
    binding = 'last'
    escaped
  end
  def lexical_borrow(value)
    synchronous(value) { |item| [item, block_given?, yield(item)] }
  end
  def lexical_borrow_use(value)
    lexical_borrow(value) { |item| item }
  end
  def recursive_borrow(depth, hook)
    if depth > 0
      synchronous(depth) { |item| recursive_borrow(item - 1, hook) }
    else
      hook.call(depth)
      depth
    end
  end
  def select_argument(value, hook)
    hook.call(value)
    value
  end
  def argument_guard(value, hook)
    synchronous(select_argument(value, hook)) { |item| [value, item] }
  end
  def fallback_then_borrow(value, hook)
    binding = value
    result = synchronous(value) { |item| [binding, item] }
    hook.call(value)
    synchronous('changed') { |item| binding = item }
    binding = 'final'
    result
  end
end
