# frozen_string_literal: true
require 'json'
require_relative 'block_dispatch_fixture'
require_relative '../compiler/class_loader'
info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: File.expand_path('block_dispatch_fixture.rb', __dir__))
host = BlockDispatchFixture.new
host.define_singleton_method(:receive) { |_v, amount: nil, &given| given }
host.singleton_class.send(:private, :receive)
block = proc { :retained }
events = []
Kernel.define_singleton_method(:__tumbler_after_keywords) do
  events << :checkpoint
  block.define_singleton_method(:marker) { :singleton }
  GC.start; GC.compact
end
result = host.implicit(7, amount: 9, &block)
negative = ARGV.fetch(0).end_with?('-negative')
raise 'mutation callback replayed' unless events == [:checkpoint]
raise 'checkpoint lost the caller Proc' unless result.equal?(block)
stats = info[:stats].call
raise 'wrong private control' unless stats[:block_private_calls] == (negative ? 1 : 0)
raise 'frame leaked' unless stats[:active_frames] == 0
puts JSON.generate(checks: negative ? 0 : 4, matches: result.equal?(block), negative: negative, stats: stats)
