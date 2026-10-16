# frozen_string_literal: true
require 'json'
require_relative 'signature_fixture'
require_relative '../compiler/class_loader'
SignatureFixture.instance_methods(false).each { |name| SignatureFixture.send(:alias_method, "ruby_#{name}", name) }
info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: File.expand_path('signature_fixture.rb', __dir__))
host = SignatureFixture.new
checks = 0
check = ->(ok, label) { raise label unless ok; checks += 1 }
marker = Object.new
values = [proc { marker }, -> { marker }, Class.new(Proc).new { marker }]
singleton = proc { marker }
singleton.define_singleton_method(:to_proc) { raise 'must not convert a Proc' }
values << singleton
receiver = Object.new
receiver.define_singleton_method(:receive) { |_v, amount: nil, &given| given }
values.each do |value|
  expected = host.ruby_block_value(&value)
  actual = host.block_value(&value)
  check.call(expected.equal?(value) && actual.equal?(value), 'entry Proc identity')
  check.call(actual.binding.local_variable_get(:marker).equal?(marker), 'captured binding')
  check.call(host.forwarded(receiver, 1, &value).equal?(host.ruby_forwarded(receiver, 1, &value)), 'public forwarding identity')
end
# The original Ruby predicate body has its own escaping iterator block. Its
# binding must expose the actual incoming Proc, including subclasses/singletons.
original_reject = Array.instance_method(:reject)
bind = UnboundMethod.instance_method(:bind)
held = nil
begin
  Array.define_method(:reject) { |&given| held = given; :retained }
  UnboundMethod.define_method(:bind) { |_receiver| raise 'intercepted internal binding' }
  values.each do |value|
    check.call(host.predicate([1], ignored: marker, &value) == :retained, 'original body result')
    context = held.binding
    check.call(context.local_variable_get(:block).equal?(value), 'original-body Proc identity')
    check.call(context.local_variable_get(:ignored).equal?(marker), 'normalized keyword identity')
    GC.start; GC.verify_compaction_references(double_heap: true, toward: :empty)
    check.call(context.local_variable_get(:block).equal?(value), 'retained original binding after GC')
  end
ensure
  Array.define_method(:reject, original_reject)
  UnboundMethod.define_method(:bind, bind)
end
check.call(info[:stats].call[:active_frames] == 0, 'capture frame cleanup')
puts JSON.generate(checks: checks, stats: info[:stats].call)
