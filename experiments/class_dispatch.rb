# frozen_string_literal: true
# Isolate per-call allocations. The same captured UnboundMethod driver is used
# for both original Ruby and installed native bodies; this is not a Rails result.
require 'json'
require 'objspace'
require '/tumbler/tests/class_dispatch_fixture'
require '/tumbler/compiler/class_loader'
mode, directory = ARGV
names = %w[explicit implicit literal_self keyword zero nesting]
methods = names.to_h { |name| [name, DispatchFixture.instance_method(name)] }
if mode != 'ruby'
  Tumbler::ClassLoader.install(directory, source: '/tumbler/tests/class_dispatch_fixture.rb')
  methods = names.to_h { |name| [name, DispatchFixture.instance_method(name)] }
end
receiver = Object.new
def receiver.accept(value = nil, amount: nil); value; end
instance = DispatchFixture.new
value = Object.new
arguments = {'explicit'=>[receiver, value], 'implicit'=>[value], 'literal_self'=>[value],
             'keyword'=>[receiver, value], 'zero'=>[receiver], 'nesting'=>[]}
count = 100_000
samples = methods.map do |name, method|
  args = arguments.fetch(name)
  2_000.times { method.bind_call(instance, *args) }
  GC.start
  before = GC.stat(:total_allocated_objects)
  cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  count.times { method.bind_call(instance, *args) }
  elapsed = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
  allocated = GC.stat(:total_allocated_objects) - before
  # A separate untimed retention snapshot attributes internal VM objects.
  # Disable collection only for this bounded 5,000-call census.
  GC.start
  imemo_before, imemo_after = {}, {}
  GC.disable
  begin
    ObjectSpace.count_imemo_objects(imemo_before)
    5_000.times { method.bind_call(instance, *args) }
    ObjectSpace.count_imemo_objects(imemo_after)
  ensure
    GC.enable
  end
  imemo_delta = imemo_after.to_h { |kind, number| [kind, number - imemo_before.fetch(kind, 0)] }.reject { |_, delta| delta == 0 }
  {method: name, calls: count, allocated_objects: allocated, cpu_seconds: elapsed,
   imemo_snapshot_calls: 5000, retained_imemo_delta: imemo_delta}
end
puts JSON.generate(mode: mode, ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, samples: samples,
                   stats: mode == 'ruby' ? {} : TumblerClassNative.stats)
