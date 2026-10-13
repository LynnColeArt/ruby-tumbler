# frozen_string_literal: true
# Install one unchanged real-library method, before upstream tests load Hana.
require '/tmp/app/lib/hana'
require '/tumbler/compiler/class_loader'
directory = ENV.fetch('TUMBLER_CORPUS_UNIT')
Tumbler::ClassLoader.install(directory, source: '/tmp/app/lib/hana.rb')
at_exit do
  stats = TumblerClassNative.stats
  raise 'upstream suite did not execute native Hana method' unless stats[:root_entries] > 0
  puts JSON.generate(tumbler_native_hana: stats.merge(ruby: RUBY_DESCRIPTION, yjit: RubyVM::YJIT.enabled?))
end
