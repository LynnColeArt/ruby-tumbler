# frozen_string_literal: true
class OwnedRuntimeFixture
  def step(value)
    value + 1
  end

  def alternate_step(value)
    value + 3
  end

  def sum(left, right)
    left + right
  end

  def difference(left, right)
    left - right
  end

  def product(left, right)
    left * right
  end

  def less(left, right)
    left < right
  end

  def equal(left, right)
    left == right
  end

  def first(left, right)
    left
  end

  def captured(value)
    first(value, value = 2)
  end

  def chain(value)
    step(self.step(value)) * 2
  end

  def choose(condition, value)
    if condition
      value + 3
    else
      value - 2
    end
  end

  def branch(value)
    choose(value > 0, value)
  end

  def fold(seed = 7, count = 32)
    i = 0
    value = seed
    while i < count
      value = step(value)
      i = i + 1
    end
    value
  end

  def identity(value)
    value
  end

  def immediate(value)
    identity(nil)
    identity(value > 0)
  end

  def decorate(value)
    '[' + value + ']'
  end

  def alternate_decorate(value)
    '{' + value + '}'
  end

  def render(value)
    'row:' + decorate(value) + "\n"
  end

  def render_size(value)
    render(value).bytesize
  end

  def after(callback, value)
    callback.call()
    render(value)
  end

  def arithmetic_after(callback, value)
    callback.call()
    chain(value)
  end

  def snapshot(callback, value)
    before = '[' + value + ']'
    callback.call(value)
    before + ':' + value
  end

  def short_circuit(callback, value)
    value && callback.call()
  end

  def short_or(callback, value)
    value || callback.call()
  end

  def literal
    'literal'
  end

  def recursive(value)
    if value > 0
      recursive(value - 1)
    else
      value
    end
  end

  def forward(value)
    identity(value)
  end

  def array_of(value)
    [value, value]
  end

  def hash_of(key, value)
    {key => value}
  end

  def empty_array
    []
  end

  def empty_hash
    {}
  end

  def at(receiver, key)
    receiver[key]
  end

  def put(receiver, key, value)
    receiver[key] = value
  end

  def push(receiver, value)
    receiver << value
  end

  def size_of(receiver)
    receiver.size
  end

  def keys_of(receiver)
    receiver.keys
  end

  def clear_of(receiver)
    receiver.clear
  end

  def freeze_of(receiver)
    receiver.freeze
  end

  def frozen_of(receiver)
    receiver.frozen?
  end

  def same(left, right)
    left.equal?(right)
  end

  def text(value)
    value.to_s
  end

  def array_cycle
    value = []
    value << value
    value
  end

  def hash_cycle
    value = {}
    value['self'] = value
    value
  end

  def mixed_cycle
    value = []
    hash = {'array' => value}
    value << hash
    hash
  end

  def shared_graph(value)
    child = [value]
    [child, child]
  end

  def deep_graph(count)
    i = 0
    value = []
    while i < count
      value = [value]
      i = i + 1
    end
    value
  end

  def key_timing(callback, key)
    {key => 'first', 'second' => callback.call(key)}
  end

  def graph_after(callback, value)
    before = [value, {'saved' => value}]
    callback.call(value)
    [before, value]
  end

  def response(value)
    body = render(value)
    [200, {'content-type' => 'text/plain', 'content-length' => body.bytesize.to_s}, [body]]
  end

  def alternate_response(value)
    body = decorate(value)
    [201, {'content-type' => 'text/plain', 'content-length' => body.bytesize.to_s}, [body]]
  end

  def response_after(callback, value)
    callback.call()
    response(value)
  end

  def call(env)
    if env['PATH_INFO'] == '/'
      response(env['QUERY_STRING'])
    else
      [404, {'content-type' => 'text/plain'}, ['missing']]
    end
  end

  def length_of(receiver)
    receiver.length
  end

  def paired_keys(key)
    [{key => 1}, {key => 2}]
  end

  def captured_array(value)
    [value, value = 'after']
  end

  def captured_hash(value)
    {value => (value = 'after'), value => value}
  end

  def graph_forward(value)
    [identity(value), value]
  end

  def consume(response, limit = 16)
    body = response[2]
    i = 0
    bytes = 0
    while i < body.size && i < limit
      bytes = bytes + body[i].bytesize
      i = i + 1
    end
    bytes
  end

  def serve(value, limit = 16)
    consume(response(value), limit)
  end

  def serve_after(callback, value, limit)
    callback.call(value)
    serve(value, limit)
  end

  def retain_chunk(response, index)
    response[2][index]
  end

  def parts(value)
    [200, {'content-type' => 'text/plain'}, [render(value), value, '', render(value)]]
  end

  def serve_parts(value, limit = 16)
    consume(parts(value), limit)
  end
end
