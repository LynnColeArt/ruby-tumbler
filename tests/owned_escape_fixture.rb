# frozen_string_literal: true
class OwnedRuntimeFixture
  def identity(value)
    value
  end
  def decorate(value)
    '[' + value + ']'
  end
  def alternate_decorate(value)
    value
  end
  def render(value)
    '<p>' + decorate(value) + '</p>'
  end
  def response(value)
    [200, {'content-length' => render(value).bytesize.to_s}, [render(value)]]
  end
  def parts(value)
    [200, {'content-type' => 'text/plain'}, [render(value), value, '', render(value)]]
  end
  def emit(packet, destination, cap = 16)
    entries = packet[2]
    cursor = 0
    while cursor < entries.length && cursor < cap
      destination << entries[cursor]
      cursor = cursor + 1
    end
    destination
  end
  def write(value, destination, limit = 16)
    emit(response(value), destination, limit)
  end
  def write_parts(value, destination, limit = 16)
    emit(parts(value), destination, limit)
  end
  def empty_response(value)
    [204, {}, []]
  end
  def write_empty(value, destination, limit = 16)
    self.emit(self.empty_response(value), destination, limit)
  end
  def empty
    '' + ''
  end
  def fresh(value, limit = 16)
    write(value, empty, limit)
  end
  def fresh_parts(value, limit = 16)
    write_parts(value, empty, limit)
  end
  def reuse(value, destination, limit = 16)
    destination.clear
    write(value, destination, limit)
  end
  def reuse_parts(value, destination, limit = 16)
    destination.clear
    write_parts(value, destination, limit)
  end
  def after(callback, value, destination, limit = 16)
    callback.call(value)
    write_parts(value, destination, limit)
  end
  def after_destination(callback, value, destination, limit = 16)
    callback.call(destination)
    write_parts(value, destination, limit)
  end
  def effectful(packet, destination, cap, callback)
    body = packet[2]
    i = 0
    while i < body.size && i < cap
      destination << body[i]
      callback.call(destination)
      i = i + 1
    end
    destination
  end
  def append(destination, value)
    destination << value
  end
  def clear(destination)
    destination.clear
  end
  def at(value, index)
    value[index]
  end
  def put(value, index, item)
    value[index] = item
  end
  def push(value, item)
    value << item
  end
  def array(value)
    [value]
  end
  def empty_array
    []
  end
  def hash(key, value)
    {key => value}
  end
  def freeze_of(value)
    value.freeze
  end
  def equal_identity(left, right)
    left.equal?(right)
  end
  def invoke(callback, value)
    callback.call(value)
  end

  def make_writer(destination)
    ->(value) { write_parts(value, destination, 4) }
  end

  def bindings(value)
    read = -> { value }
    set = ->(replacement) { value = replacement }
    value = 'rebound'
    [read, set]
  end

  def nested(value)
    ->(replacement) { value = replacement; -> { value } }
  end

  def cycle(value)
    callback = -> { value; callback }
    callback
  end

  def exercise(value, destination, hook, fail_at)
    cursor = 0
    callback = ->(chunk) {
      write_parts(chunk, destination, 4)
      hook.call(chunk)
      cursor = cursor + 1
      if cursor == fail_at
        raise RuntimeError
      end
    }
    begin
      callback.call(value)
      callback.call(value)
      callback.call(value)
    rescue RuntimeError
      destination << '|rescue|'
    ensure
      destination << '|ensure|'
    end
    destination
  end

  def recover_native(packet, destination, cap)
    begin
      emit(packet, destination, cap)
    rescue TypeError
      destination << '|type|'
    ensure
      destination << '|ensure|'
    end
    destination
  end

  def ensure_error(destination)
    begin
      begin
        destination << 'body'
        raise TypeError
      ensure
        destination << '|inner|'
        raise RuntimeError
      end
    rescue RuntimeError
      destination << '|outer|'
    ensure
      destination << '|done|'
    end
    destination
  end

  def unmatched(destination)
    begin
      raise TypeError
    rescue RuntimeError
      destination << 'wrong'
    ensure
      destination << 'cleanup'
    end
  end

  def otherwise(destination, fail)
    begin
      if fail
        raise FrozenError
      end
      destination << 'body'
    rescue TypeError
      destination << 'wrong'
    rescue RuntimeError
      destination << 'rescue'
    else
      destination << 'else'
    ensure
      destination << 'ensure'
    end
  end

  def tail(callback, value, destination)
    callback.call(value)
    write_parts(value, destination, 4)
  end

  def local_run(value, destination, cap)
    destination.clear
    callback = ->(chunk) { write_parts(chunk, destination, cap) }
    callback.call(value)
  end

  def rescued_run(value, destination, cap)
    destination.clear
    callback = ->(chunk) { write_parts(chunk, destination, cap); raise RuntimeError }
    begin
      callback.call(value)
    rescue RuntimeError
      destination
    ensure
      destination << '!'
    end
  end
  def boxed_parameter(value)
    read = -> { value }
    value = 'later'
    read.call
  end

  def shadow(value)
    callback = ->(value) { value }
    [callback.call('inner'), value]
  end

  def cleanup_call(value, destination, cap)
    begin
      emit(value, destination, cap)
    ensure
      write_parts('cleanup', destination, 1)
    end
  end
  def local_bindings(value, hook)
    reader = -> { value }
    setter = ->(replacement) { value = replacement }
    value = 'rebound'
    before = reader.call
    setter.call('after')
    hook.call(value)
    [before, reader.call]
  end

  def repeat_local(value, count)
    callback = ->(item) {
      if item
        scratch = item
      end
      scratch
    }
    cursor = 0
    result = []
    while cursor < count
      result << callback.call(value)
      result << callback.call(nil)
      cursor = cursor + 1
    end
    result
  end

  def nested_calls(value)
    calls = 0
    callback = ->(item) { calls = calls + 1; [item, calls] }
    callback.call(callback.call(value))
  end

  def arity_order(destination, hook)
    callback = ->(item) { destination << 'body'; item }
    begin
      callback.call(hook.call(destination), destination)
    rescue ArgumentError
      destination << 'arity'
    ensure
      destination << 'ensure'
    end
    destination
  end

  def local_protected(value, destination, hook)
    callback = ->(item) {
      begin
        destination << item
        hook.call(item)
      rescue RuntimeError
        destination << 'inner-rescue'
      ensure
        destination << 'inner-ensure'
      end
    }
    begin
      callback.call(value)
    ensure
      destination << 'outer-ensure'
    end
    destination
  end

  def mixed_bindings(value, hook)
    escaping = -> { value }
    setter = ->(replacement) { value = replacement }
    setter.call('after')
    hook.call(value)
    escaping
  end

  def escaping_alias(value)
    callback = -> { value }
    alias_value = callback
    [callback.call, alias_value]
  end

  def inspect_local(value)
    callback = -> { value }
    [callback.frozen?, callback.equal?(callback), callback.call]
  end

  def reassigned(value)
    callback = -> { value }
    callback = -> { 'after' }
    callback.call
  end

  def preceding_read(value)
    if false
      callback = nil
    end
    before = callback
    callback = -> { value }
    [before, callback.call]
  end

  def captured_callable(value)
    callback = -> { value }
    outer = -> { callback.call }
    outer.call
  end

  def bounded_calls(destination, count)
    callback = ->(remaining) {
      if remaining > 0
        destination << '.'
        bounded_calls(destination, remaining - 1)
      end
    }
    callback.call(count)
    destination
  end

  def reset_binding(value, destination, limit)
    destination.clear
    callback = ->(chunk) { write_parts(chunk, destination, limit) }
    limit = 1
    callback.call(value)
  end
  def local_cleanup(packet, destination, cap)
    callback = ->(limit) { emit(packet, destination, limit) }
    begin
      callback.call(cap)
    ensure
      write_parts('cleanup', destination, 1)
    end
  end
  def zero_arguments(destination, hook)
    callback = -> { hook.call }
    begin
      callback.call
    rescue IndexError
      destination << 'index'
    ensure
      destination << 'ensure'
    end
    destination
  end
  def call_zero(callback)
    callback.call
  end
  def nested_parameter
    ->(value) { [-> { value }, ->(replacement) { value = replacement }] }
  end
end
