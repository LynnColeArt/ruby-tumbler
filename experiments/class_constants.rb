# frozen_string_literal: true
require 'json'
require 'objspace'
require '/tumbler/tests/class_constants_fixture'
require '/tumbler/compiler/class_loader'
mode, directory = ARGV
klass = ConstantFixtureScope::Child
Tumbler::ClassLoader.install(directory, source: '/tumbler/tests/class_constants_fixture.rb') unless mode == 'ruby'
instance = klass.new
count = 100_000
samples = %i[literal own inherited outer qualified rooted repeated].map do |name|
  method = klass.instance_method(name)
  2_000.times { method.bind_call(instance) }
  GC.start
  before = GC.stat(:total_allocated_objects)
  cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  count.times { method.bind_call(instance) }
  elapsed = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
  allocated = GC.stat(:total_allocated_objects) - before
  GC.start
  imemo_before, imemo_after = {}, {}
  GC.disable
  begin
    ObjectSpace.count_imemo_objects(imemo_before)
    5000.times { method.bind_call(instance) }
    ObjectSpace.count_imemo_objects(imemo_after)
  ensure
    GC.enable
  end
  delta = imemo_after.to_h { |kind, number| [kind, number - imemo_before.fetch(kind, 0)] }.reject { |_, value| value == 0 }
  {method: name, calls: count, cpu_seconds: elapsed, allocated_objects: allocated,
   imemo_snapshot_calls: 5000, retained_imemo_delta: delta}
end
puts JSON.generate(mode: mode, ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?, samples: samples,
                   stats: mode == 'ruby' ? {} : TumblerClassNative.stats)
