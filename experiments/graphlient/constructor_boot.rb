# frozen_string_literal: true
require 'bundler/setup'
require '/tmp/app/spec/spec_helper'
require '/tumbler/compiler/class_loader'
base = ENV.fetch('TUMBLER_GRAPHLIENT_CONSTRUCTOR_BASE', '/tumbler/build/graphlient-constructor')
mode = ENV.fetch('TUMBLER_GRAPHLIENT_CONSTRUCTOR_MODE', 'constructor')
source = '/tmp/app/lib/graphlient/query/serializer'
units = {indent: Tumbler::ClassLoader.install(base + '/indent', source: source + '.rb')}
units[:predicates] = Tumbler::ClassLoader.install(base + '/predicates', source: source + '/arguments.rb')
units[:constructor] = Tumbler::ClassLoader.install(base + '/' + mode, source: source + '.rb')
at_exit do
  stats = units.to_h { |name, unit| [name, unit[:stats].call] }
  raise 'constructor not exercised' unless stats[:constructor][:root_entries] > 0
  raise 'leaked frames' unless stats.values.all? { |row| row[:active_frames] == 0 }
  puts JSON.generate(tumbler_graphlient_constructor: stats, yjit: RubyVM::YJIT.enabled?)
end
