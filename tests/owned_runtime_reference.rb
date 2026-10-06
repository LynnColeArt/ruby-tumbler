# frozen_string_literal: true
require 'json'
require_relative ENV.fetch('TUMBLER_OWNED_FIXTURE', 'owned_runtime_fixture')

# Reference protocol for the bounded owned-runtime experiment. Mutated core
# methods are restored before harness bookkeeping/JSON serialization.
class OwnedReference
  attr_reader :object
  def initialize
    @object = OwnedRuntimeFixture.new
    @originals = OwnedRuntimeFixture.instance_methods(false).to_h { |name| [name.to_s, OwnedRuntimeFixture.instance_method(name)] }
    @cores = %w[+ - * < <= > >= ==].to_h { |name| [name, [Integer, name.to_sym]] }
    @cores['string+'] = [String, :+]
    @cores['bytesize'] = [String, :bytesize]
    {'array<<'=>[Array,:<<], 'array[]'=>[Array,:[]], 'array[]='=>[Array,:[]=], 'array-size'=>[Array,:size],
     'hash[]'=>[Hash,:[]], 'hash[]='=>[Hash,:[]=], 'hash-size'=>[Hash,:size], 'hash-keys'=>[Hash,:keys],
     'array-clear'=>[Array,:clear], 'hash-clear'=>[Hash,:clear], 'equal?'=>[Object,:equal?], 'freeze'=>[Object,:freeze],
     'frozen?'=>[Object,:frozen?], 'integer-to_s'=>[Integer,:to_s], 'string-to_s'=>[String,:to_s],
     'array-length'=>[Array,:length], 'hash-length'=>[Hash,:length], 'array=='=>[Array,:==], 'hash=='=>[Hash,:==],
     'string<<'=>[String,:<<], 'string-clear'=>[String,:clear], 'array-each'=>[Array,:each]}.each { |k,v| @cores[k]=v }
    @builtins = @cores.to_h { |key, (owner, name)| [key, owner.instance_method(name)] }
    @core_state, @retained, @callbacks = {}, Array.new(32), 0
  end
  def define(target, source)
    OwnedRuntimeFixture.define_method(target, @originals.fetch(source))
    OwnedRuntimeFixture.send(:public, target)
  end
  def install(key, mode, visibility)
    owner, name = @cores.fetch(key)
    original = @builtins.fetch(key)
    replacement = if mode == 'changed'
      case key
      when '+' then minus = @builtins.fetch('-'); proc { |other| minus.bind_call(self, other) }
      when 'string+' then proc { |other| original.bind_call(other, self) }
      when 'bytesize' then plus = @builtins.fetch('+'); proc { plus.bind_call(original.bind_call(self), 1) }
      when 'string<<' then proc { |other| original.bind_call(self, other); original.bind_call(self, other) }
      else raise ArgumentError
      end
    else
      proc { |*args, &block| original.bind_call(self, *args, &block) }
    end
    owner.define_method(name, replacement)
    owner.send(visibility || :public, name)
  end
  def restore
    @cores.each do |key, (owner, name)|
      original = @builtins.fetch(key)
      owner.define_method(name) { |*args, &block| original.bind_call(self, *args, &block) }
      owner.send(:public, name)
    end
  end
  def callback(mode)
    proc do |*arguments|
      @callbacks = @builtins.fetch('+').bind_call(@callbacks, 1)
      case mode
      when 1 then define('step', 'alternate_step')
      when 2 then define('decorate', 'alternate_decorate')
      when 3
        @core_state['+'] = ['changed', :public]
        install('+', 'changed', :public)
      when 4 then GC.start; GC.compact
      when 5 then arguments.fetch(0).replace('after'); GC.start; GC.compact
      when 6 then raise 'callback failed'
      when 7 then define('each', 'retaining_each')
      when 8 then define('synchronous', 'keeper')
      when 9 then define('synchronous', 'synchronous')
      end
      nil
    end
  end
  def token(text)
    return nil if text == 'nil'
    return true if text == 'true'
    return false if text == 'false'
    kind, payload = text.split(':', 2)
    case kind
    when 'n' then Integer(payload, 10)
    when 's', 'f'
      string = [payload].pack('H*').force_encoding(Encoding::UTF_8)
      kind == 'f' ? string.freeze : string
    when 'v' then @retained.fetch(Integer(payload))
    when 'c' then callback(Integer(payload))
    else raise ArgumentError
    end
  end
  def result(value, inputs)
    kind = case value
    when Integer then 'integer'
    when String then 'string'
    when NilClass then 'nil'
    when TrueClass, FalseClass then 'boolean'
    when Array then 'array'
    when Hash then 'hash'
    else 'object'
    end
    heap_value = value.is_a?(Array) || value.is_a?(Hash) || value.is_a?(String) || value.is_a?(Proc) || (value.is_a?(Integer) && !(-2**62...2**62).cover?(value))
    {kind: kind, value: %w[array hash].include?(kind) ? graph(value) : kind == 'integer' ? value.to_s : kind == 'string' ? value.unpack1('H*') : kind == 'object' ? value.class.name : value,
     same_input: !!(heap_value && inputs.any? { |input| value.equal?(input) }), frozen: [String, Array, Hash, Proc].any? { |type| value.is_a?(type) } && value.frozen?, callbacks: @callbacks}
  end
  def graph(value)
    ids, queue = {}.compare_by_identity, []
    leaf = lambda do |item|
      kind = case item
      when Integer then 'integer'
      when String then 'string'
      when NilClass then 'nil'
      when TrueClass, FalseClass then 'boolean'
      else 'object'
      end
      {kind: kind, value: kind == 'integer' ? item.to_s : kind == 'string' ? item.unpack1('H*') : kind == 'object' ? item.class.name : item}
    end
    reference = lambda do |item|
      heap = item.is_a?(Array) || item.is_a?(Hash) || item.is_a?(String) || item.is_a?(Proc) || (item.is_a?(Integer) && !(-2**62...2**62).cover?(item))
      if heap
        unless ids.key?(item)
          ids[item] = queue.length
          queue << item
        end
        {ref: ids[item]}
      else leaf.call(item)
      end
    end
    reference.call(value)
    nodes, cursor = [], 0
    while cursor < queue.length
      item = queue[cursor]
      nodes << case item
      when Array then {kind: 'array', frozen: item.frozen?, items: item.map { |child| reference.call(child) }}
      when Hash then {kind: 'hash', frozen: item.frozen?, entries: item.map { |k,v| [reference.call(k),reference.call(v)] }}
      else leaf.call(item).merge(frozen: item.frozen?)
      end
      cursor += 1
    end
    {root: 0, nodes: nodes}
  end
  def command(line)
    words = line.split
    case words[0]
    when 'call', 'save', 'hold'
      retained = words[0] != 'call'
      offset = retained ? 3 : 2
      inputs = words.drop(offset).map { |text| token(text) }
      target = words[offset-1]
      begin
        @core_state.each { |key, (mode, visibility)| install(key, mode, visibility) }
        value = @object.public_send(target, *inputs)
      rescue Exception => error
        failure = {error: error.class.name, name: error.is_a?(NoMethodError) ? error.name.to_s : nil, callbacks: @callbacks}
      ensure
        restore unless @core_state.empty?
      end
      return failure if failure
      @retained[Integer(words[1])] = value if retained
      words[0] == 'hold' ? {held: Integer(words[1])} : result(value, inputs)
    when 'define' then define(words[1], words[2]); {}
    when 'remove' then OwnedRuntimeFixture.remove_method(words[1]); {}
    when 'visibility' then OwnedRuntimeFixture.send(words[2], words[1]); {}
    when 'core' then @core_state[words[1]] = [words[2], words[3]&.to_sym]; {}
    when 'collect' then GC.start; GC.compact; {}
    when 'drop' then @retained[Integer(words[1])] = nil; {}
    when 'forget' then {}
    when 'stress' then {} # Owned GC stress is compared with ordinary Ruby behavior.
    else raise ArgumentError, line
    end
  end
end

if %w[benchmark output-benchmark].include?(ARGV[0])
  object = OwnedRuntimeFixture.new
  method = object.public_method(ARGV.fetch(1))
  iterations = Integer(ARGV.fetch(2))
  reference = OwnedReference.new
  arguments = ARGV.drop(3).map { |token| reference.token(token) }
  2000.times { method.call(*arguments) }
  arguments[1].clear if ARGV[0] == 'output-benchmark' && arguments.length == 3 && arguments[1].is_a?(String)
  GC.start
  memory = lambda do
    status = File.read('/proc/self/status')
    {rss_kib: status[/^VmRSS:\s+(\d+)/, 1].to_i, peak_rss_kib: status[/^VmHWM:\s+(\d+)/, 1].to_i}
  end
  before = GC.stat
  rss_before = memory.call[:rss_kib]
  checksum_value = lambda do |value|
    case value
    when String then value.bytesize + (value.empty? ? 0 : value.getbyte(0) + value.getbyte(-1))
    when Array then value.sum { |v| checksum_value.call(v) }
    when Hash then value.sum { |k,v| checksum_value.call(k) + checksum_value.call(v) }
    else value
    end
  end
  checksum = 0
  value = nil
  cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  wall = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  iterations.times do
    value = method.call(*arguments)
    checksum += value.is_a?(Array) || value.is_a?(Hash) ? checksum_value.call(value) : value.is_a?(String) ? value.bytesize + (value.empty? ? 0 : value.getbyte(0) + value.getbyte(-1)) : value
  end
  wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall
  cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
  after = GC.stat
  memory_after = memory.call
  output = if ARGV[0] == 'output-benchmark'
    hash = 14695981039346656037
    value.each_byte { |byte| hash = ((hash ^ byte) * 1099511628211) & ((1 << 64)-1) }
    {output_hash: hash.to_s, output_bytes: value.bytesize}
  else
    {}
  end
  puts JSON.generate({mode: 'ruby', method: ARGV[1], iterations: iterations, warmup: 2000, cpu_seconds: cpu, wall_seconds: wall,
                      checksum: (checksum & ((1 << 64)-1)).to_s, allocated_objects: after[:total_allocated_objects]-before[:total_allocated_objects],
                      collections: after[:count]-before[:count], rss_before_kib: rss_before, **memory_after, **output, yjit: RubyVM::YJIT.enabled?})
else
  reference = OwnedReference.new
  STDIN.each_line { |line| puts JSON.generate(reference.command(line)) }
end
