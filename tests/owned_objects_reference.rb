# frozen_string_literal: true
require 'json'
require_relative ENV.fetch('TUMBLER_OBJECT_FIXTURE', 'owned_objects_fixture')

ENV['TUMBLER_OWNED_FIXTURE'] = ENV.fetch('TUMBLER_OBJECT_FIXTURE', 'owned_objects_fixture')
require_relative 'owned_runtime_reference'
class ObjectReference < OwnedReference
  CLASSES = ENV.fetch('TUMBLER_OBJECT_CLASSES', 'Counter,DoubleCounter,YieldCounter,EmptyCounter,ObjectHarness').split(',').map { |name| Object.const_get(name) }.freeze
  def initialize
    @object = CLASSES.last.new
    @retained, @callbacks = Array.new(32), 0
    @cores = %w[+ - * < <= > >= ==].to_h { |name| [name, [Integer, name.to_sym]] }
    @builtins = @cores.to_h { |key, (owner, name)| [key, owner.instance_method(name)] }
    @core_state = {}
    @originals = CLASSES.flat_map do |klass|
      (klass.instance_methods(false) + klass.private_instance_methods(false)).map { |name| ["#{klass.name}##{name}", klass.instance_method(name)] }
    end.to_h
  end
  def target(text)
    owner, name = text.split('#', 2)
    [Object.const_get(owner), name]
  end
  def heap_value(value)
    super || CLASSES.any? { |klass| value.is_a?(klass) }
  end
  def result(value, inputs)
    row = super
    if CLASSES.any? { |klass| value.is_a?(klass) }
      row[:same_input] = inputs.any? { |input| value.equal?(input) }
      row[:frozen] = value.frozen?
    end
    row
  end
  def callback(mode)
    raise ArgumentError unless [0,4,6].include?(mode)
    proc do |*|
      @callbacks = @builtins.fetch('+').bind_call(@callbacks, 1)
      GC.start if mode == 4
      GC.compact if mode == 4
      raise 'callback failed' if mode == 6
      nil
    end
  end
  def line(text)
    op, *args = text.split
    return {} if %w[stress collect].include?(op) && (GC.start || true)
    if op == 'core'
      @core_state[args[0]] = [args[1], args[2]&.to_sym]
      return {}
    end
    if %w[define remove visibility].include?(op)
      klass, name = target(args[0])
      case op
      when 'define'
        klass.define_method(name, @originals.fetch(args[1])); klass.send(:public, name)
      when 'remove' then klass.remove_method(name)
      when 'visibility' then klass.send(args[1], name)
      end
      return {}
    end
    return {} if op == 'forget'
    if op == 'drop'
      @retained[Integer(args[0])] = nil
      return {}
    end
    retained = %w[save hold].include?(op)
    slot = Integer(args.shift) if retained
    _, name = target(args.shift)
    inputs = args.map { |v| token(v) }
    begin
      @core_state.each { |key, (mode, visibility)| install(key, mode, visibility) }
      value = @object.public_send(name, *inputs)
    ensure
      restore unless @core_state.empty?
    end
    @retained[slot] = value if retained
    op == 'hold' ? {held: slot} : result(value, inputs)
  rescue Exception => e
    {error: e.class.name, name: e.is_a?(NoMethodError) ? e.name.to_s : nil, callbacks: @callbacks}
  end
end
if $PROGRAM_NAME == __FILE__
  reference = ObjectReference.new
  if ARGV[0] == 'benchmark'
    method = reference.object.public_method(ARGV.fetch(1).split('#').last)
    iterations = Integer(ARGV.fetch(2))
    arguments = ARGV.drop(3).map { |v| reference.token(v) }
    2000.times { method.call(*arguments) }
    GC.start
    before = GC.stat
    checksum = 0
    cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    wall = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    iterations.times { checksum += method.call(*arguments) }
    wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - wall
    cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
    after = GC.stat
    status = File.read('/proc/self/status')
    puts JSON.generate(cpu_seconds: cpu, wall_seconds: wall, checksum: (checksum & ((1 << 64)-1)).to_s,
                       allocated_objects: after[:total_allocated_objects]-before[:total_allocated_objects],
                       collections: after[:count]-before[:count], rss_kib: status[/^VmRSS:\s+(\d+)/,1].to_i,
                       peak_rss_kib: status[/^VmHWM:\s+(\d+)/,1].to_i, warmup: 2000, yjit: RubyVM::YJIT.enabled?)
  else
    STDIN.each_line { |line| puts JSON.generate(reference.line(line)) }
  end
end
