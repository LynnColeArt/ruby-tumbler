# frozen_string_literal: true
require 'json'
require_relative '../compiler/class_methods'
require_relative '../compiler/class_loader'

base = ARGV.fetch(0)
output = File.expand_path("#{base}/bounds")
FileUtils.mkdir_p(output)
definitions = [16, 17].map do |count|
  parameters = count.times.map { |index| "p#{index}" }
  "def inputs_#{count}(callback, #{parameters.join(', ')}); callback.call(); #{parameters.join(' + ')}; end"
end
definitions << "def many_effects(callback, value); #{Array.new(33, 'callback.call()').join('; ')}; value + 1; end"
source = "#{output}/input.rb"
File.write(source, "class ContinuationBounds\n#{definitions.join("\n")}\nend\n")
Tumbler::ClassBuild.new.compile(source, output, frame_roots: true, ordinary_calls: true)
load source
info = Tumbler::ClassLoader.install(output, source: source)
plans = info[:manifest]['semantic_pipeline']['continuations'].to_h { |plan| [plan['name'], plan] }
checks = []
assert = ->(condition, message) { raise message unless condition; checks << message }
assert.call(plans['inputs_16']['live_inputs'].length == 16, 'sixteen checkpoint inputs selected')
assert.call(!plans.key?('inputs_17'), 'seventeen checkpoint inputs stay generic')
assert.call(plans['many_effects']['prefix_statements'] == 33, 'bounded search retains all earlier effects')
receiver = ContinuationBounds.new
hits = []
callback = -> { hits << :hit }
[16, 17].each do |count|
  hits.clear
  values = Array.new(count, 1)
  assert.call(receiver.public_send("inputs_#{count}", callback, *values) == count && hits == [:hit], "input boundary result #{count}")
end
hits.clear
assert.call(receiver.many_effects(callback, 7) == 8 && hits.length == 33, 'many effects execute once before native tail')
hits.clear
value = 2**62 - 1
assert.call(receiver.many_effects(callback, value) == 2**62 && hits.length == 33, 'many effects execute once before overflow fallback')
assert.call(TumblerClassNative.stats[:continuation_integer] == 2 && TumblerClassNative.stats[:continuation_fallbacks] == 1, 'boundary controls exercised')
puts JSON.generate(checks: checks.length, stats: TumblerClassNative.stats,
                   artifacts: %w[input.rb manifest.json semantic-ir.json methods.ll tumbler_class.so].to_h { |name| [name, Digest::SHA256.file("#{output}/#{name}").hexdigest] })
