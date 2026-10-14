# frozen_string_literal: true
require 'bundler/setup'
require '/tmp/app/spec/spec_helper'
require '/tumbler/compiler/class_loader'
indent = Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_GRAPHLIENT_INDENT', '/tumbler/build/graphlient/repeat'), source: '/tmp/app/lib/graphlient/query/serializer.rb')
predicates = Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_GRAPHLIENT_PREDICATES'), source: '/tmp/app/lib/graphlient/query/serializer/arguments.rb')
at_exit do
  stats = predicates[:stats].call
  raise 'no compiled module helper executed' unless stats[:original_predicate_bodies] + stats[:array_predicates] > 0
  raise 'leaked native frame' unless stats[:active_frames] == 0 && indent[:stats].call[:active_frames] == 0
  puts JSON.generate(tumbler_graphlient_predicates: stats.merge(indent_repeats: indent[:stats].call[:literal_repeats], ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?))
end
