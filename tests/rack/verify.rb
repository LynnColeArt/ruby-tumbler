# frozen_string_literal: true

require_relative '../../compiler/tumbler'
require_relative '../../experiments/rack_fixture'
gem 'rack', '3.2.7'
require 'rack/lint'
require 'rack/mock_request'

root = File.expand_path('../..', __dir__)
output = File.expand_path(ARGV.fetch(0), root)
graph = ARGV[1] == 'graph'
if graph
  require_relative '../../experiments/build_request_calls'
else
  Tumbler::Build.new.compile(File.join(root, 'experiments/request_kernels.rb'), output)
end
require File.join(output, 'tumbler_native.so')
original = TumblerRack.original_kernels(calls: graph)
ruby_app = Rack::Lint.new(TumblerRack::App.new(original, graph: graph))
native_app = Rack::Lint.new(TumblerRack::App.new(TumblerNative, graph: graph))
manual_app = Rack::Lint.new(TumblerRack::App.new(original, manual: true))
checks = []
assert = lambda do |condition, name|
  raise "FAIL: #{name}" unless condition
  checks << { name: name, passed: true }
end

def env_for(method, path, title, text, log)
  Rack::MockRequest.env_for("http://example.test#{path}", method: method).merge(
    'tumbler.title_html' => title, 'tumbler.text_html' => text, 'tumbler.close_log' => log)
end

def consume(app, env)
  body = nil
  status, headers, body = app.call(env)
  chunks = []
  body.each { |chunk| chunks << [chunk.bytes, chunk.encoding.name] }
  [status, headers, chunks]
ensure
  body.close if body
end

values = ['', 'title', 'é', '世界', "a\0b", 'x' * 128, 'x' * 1024, 'x' * 4096]
values.product(values).each_with_index do |(title, text), index|
  %w[GET HEAD].each do |method|
    outcomes = [ruby_app, native_app, manual_app].map do |app|
      log = []
      response = consume(app, env_for(method, '/page', title, text, log))
      assert.call(log == [:closed], "body closes once #{index}/#{method}")
      assert.call(response[2].empty?, "HEAD emits no chunks #{index}") if method == 'HEAD'
      response
    end
    assert.call(outcomes.uniq.length == 1, "status/headers/bytes agree #{index}/#{method}")
  end
end
[%w[GET /missing], %w[HEAD /missing], %w[POST /page]].each do |method, path|
  outcomes = [ruby_app, native_app].map { |app| consume(app, env_for(method, path, '', '', [])) }
  assert.call(outcomes[0] == outcomes[1], "routing agrees #{method} #{path}")
  assert.call(outcomes[0][0] == (path == '/missing' ? 404 : 405), "routing status #{method} #{path}")
end

def response_outcome(app, title, text)
  response_env_outcome(app, env_for('GET', '/page', title, text, []))
end

def response_env_outcome(app, env)
  consume(app, env)
rescue StandardError => error
  [:error, error.class, error.is_a?(NoMethodError) ? [error.name, error.args] : error.message]
end

# Legal Ruby inputs outside the fast domain retain their original behavior.
[[nil, false], [42, 'body'], ['a'.b, 'é'], ['x'.encode('UTF-16LE'), 'body']].each_with_index do |(title, text), index|
  assert.call(response_outcome(ruby_app, title, text) == response_outcome(native_app, title, text), "Rack fallback #{index}")
end
factory = lambda do
  title = +'before'
  log = []
  converter = Object.new
  converter.define_singleton_method(:to_s) { log << :converted; title.replace('longer after'); GC.start; GC.compact; 'body' }
  [title, converter, log]
end
expected_inputs, actual_inputs = factory.call, factory.call
expected = response_outcome(ruby_app, *expected_inputs.take(2))
actual = response_outcome(native_app, *actual_inputs.take(2))
assert.call(expected == actual && expected_inputs[2] == actual_inputs[2] && actual_inputs[2].length == 2,
            'Rack preserves conversions and snapshots across its two kernel calls')

saved_plus = String.instance_method(:+)
changed_env = env_for('GET', '/page', 'title', 'body', [])
begin
  String.define_method(:+) { |other| saved_plus.bind_call(self, other).concat('!') }
  expected = response_env_outcome(ruby_app, changed_env.dup)
  actual = response_env_outcome(native_app, changed_env.dup)
  assert.call(expected == actual && actual[0] == 200, 'Rack observes changed String operator on the page route')
  String.class_eval { private :+ }
  expected = response_env_outcome(ruby_app, changed_env.dup)
  actual = response_env_outcome(native_app, changed_env.dup)
  assert.call(expected == actual && actual[1] == NoMethodError && actual[2][0] == :+,
              'Rack preserves private operator error from the rendering kernel')
ensure
  String.define_method(:+, saved_plus)
  String.class_eval { public :+ }
end
GC.verify_compaction_references(double_heap: true, toward: :empty)
assert.call(consume(ruby_app, env_for('HEAD', '/page', 'title', 'body', [])) ==
            consume(native_app, env_for('HEAD', '/page', 'title', 'body', [])), 'Rack works after fallback exceptions and compaction')
report = { schema_version: 1, runtime: RUBY_DESCRIPTION,
           rack: Gem.loaded_specs.fetch('rack').version.to_s,
           compiler_manifest: JSON.parse(File.read(File.join(output, 'manifest.json'))),
           checks: checks, count: checks.length }
path = File.join(root, graph ? 'benchmarks/results/rack-call-verification.json' : 'benchmarks/results/rack-verification.json')
FileUtils.mkdir_p(File.dirname(path))
File.write(path, JSON.pretty_generate(report) + "\n")
puts "PASS: #{checks.length} Rack::Lint and behavior checks"
