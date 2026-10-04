# frozen_string_literal: true
require File.expand_path('config/environment.rb', Dir.pwd)
Rails.application.eager_load!
require '/tumbler/compiler/class_loader'
klass = ActionView::Helpers::TagHelper::TagBuilder
original = klass.instance_method(:content_tag_string)
Tumbler::ClassLoader.install(ARGV.fetch(0, '/tumbler/build/rails-class/tag-mismatch'),
  source: Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb')
builder = klass.new(ActionView::Base.empty)
expected = original.bind_call(builder, 'a', '<unsafe>', {href: '/x?a=1&b=2'})
actual = builder.content_tag_string('a', '<unsafe>', {href: '/x?a=1&b=2'})
raise 'lookup mismatch changed result' unless actual == expected && actual.class == expected.class && actual.html_safe?
raise 'mismatched ELF enabled fusion' unless TumblerClassNative.stats.slice(:fused, :fallback) == {fused: 0, fallback: 1}
puts JSON.generate(checks: 2, stats: TumblerClassNative.stats)
