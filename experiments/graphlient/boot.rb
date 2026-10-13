# frozen_string_literal: true
require 'bundler/setup'
require '/tmp/app/spec/spec_helper'
require '/tumbler/compiler/class_loader'
directory = ENV.fetch('TUMBLER_GRAPHLIENT_UNIT')
Tumbler::ClassLoader.install(directory, source: '/tmp/app/lib/graphlient/query/serializer.rb')
at_exit do
  stats = TumblerClassNative.stats
  raise 'no compiled serializer method executed' unless stats[:root_entries] + stats[:literal_repeats] > 0
  raise 'leaked native frame' unless stats[:active_frames] == 0
  puts JSON.generate(tumbler_graphlient: stats.merge(ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?))
end
