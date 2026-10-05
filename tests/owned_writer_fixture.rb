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
end
