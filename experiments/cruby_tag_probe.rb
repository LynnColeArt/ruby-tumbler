# frozen_string_literal: true
require 'json'
require File.expand_path('config/environment.rb', Dir.pwd)
Rails.application.eager_load!
require '/tumbler/compiler/class_loader'
require '/tumbler/build/cruby-internals/cruby_call_probe'
mode = ARGV.fetch(0)
klass = ActionView::Helpers::TagHelper::TagBuilder
original = klass.instance_method(:content_tag_string)
source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb'
Tumbler::ClassLoader.install("/tumbler/build/rails-entry/tag-#{mode}", source: source)
builder = klass.new(ActionView::Base.empty)
expected = original.bind_call(builder, 'a', 'value', nil, false)
200.times { builder.content_tag_string('a', 'value', nil, false) }
before = TumblerClassNative.stats
TumblerCRubyCallProbe.reset
count = 5_000
count.times do
  actual = builder.content_tag_string('a', 'value', nil, false)
  raise 'tag result mismatch' unless actual == expected && actual.class == expected.class &&
    actual.encoding == expected.encoding && actual.html_safe? == expected.html_safe?
end
counts = TumblerCRubyCallProbe.snapshot
after = TumblerClassNative.stats
delta = after.to_h { |key, value| [key, value - before.fetch(key, 0)] }
raise "expected all fused tags: #{delta.inspect}; probe #{counts.inspect}" unless delta[:fused] == count && delta[:fallback] == 0
raise 'probe did not see ancestors' unless counts[:ancestors] == count
raise 'probe did not see direct calls' unless counts[:fcall_kw] + counts[:public_kw] == delta[:direct_calls]
raise 'probe did not see lexical calls' unless counts[:proc] == delta[:lexical_calls]
puts JSON.generate(ruby: RUBY_DESCRIPTION, mode: mode, tags: count, checks: count + 4,
                   api_counts: counts, native_counters: delta, diagnostic_only: true)
