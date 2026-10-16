# frozen_string_literal: true
require 'bundler/setup'
require 'ostruct'
require 'mutex_m'
require 'graphlient'
require 'json'
require '/tumbler/compiler/class_loader'
klass = Graphlient::Query::Serializer
original = klass.instance_method(:initialize)
checks = 0
check = ->(ok, label) { raise label unless ok; checks += 1 }
source = '/opt/corpus-source/lib/graphlient/query/serializer.rb'
base = ENV.fetch('TUMBLER_GRAPHLIENT_CONSTRUCTOR_BASE', '/tumbler/build/graphlient-constructor')
mode = ENV.fetch('TUMBLER_GRAPHLIENT_CONSTRUCTOR_MODE', 'constructor')
indent = Tumbler::ClassLoader.install(base + '/indent', source: source)
predicates = Tumbler::ClassLoader.install(base + '/predicates', source: source.sub(/\.rb\z/, '/arguments.rb'))
info = Tumbler::ClassLoader.install(base + '/' + mode, source: source)
check.call(klass.private_method_defined?(:initialize), 'constructor remains private')
10.times do
  left, right = klass.allocate, klass.allocate
  check.call(original.bind_call(left) == right.send(:initialize), 'empty initialization result')
  check.call(left.instance_variables.sort == right.instance_variables.sort, 'initialized fields')
  left.instance_variables.each { |name| check.call(left.instance_variable_get(name) == right.instance_variable_get(name), 'field value') }
  check.call(!left.query_str.equal?(right.query_str), 'fresh query string identity')
  check.call(!left.instance_variable_get(:@variables).equal?(right.instance_variable_get(:@variables)), 'fresh variables hash')
end
marker = Object.new
block = proc { marker }
left, right = klass.allocate, klass.allocate
expected = original.bind_call(left, &block)
actual = right.send(:initialize, &block)
check.call(actual.equal?(expected) && actual.equal?(marker), 'block result identity')
check.call(left.to_s == right.to_s, 'query output')
query_block = proc { query { invoice(id: 7) { line_items } } }
query_left, query_right = klass.allocate, klass.allocate
original.bind_call(query_left, &query_block)
query_right.send(:initialize, &query_block)
check.call(query_left.to_s == query_right.to_s && query_right.to_s.include?('line_items'), 'nested query output')
check.call(right.instance_variable_get(:@last_block).equal?(block), 'original DSL Proc identity')
check.call(right.instance_variable_get(:@last_block).binding.local_variable_get(:marker).equal?(marker), 'caller binding survives')
GC.start; GC.verify_compaction_references(double_heap: true, toward: :empty)
check.call(right.instance_variable_get(:@context).keys.first.equal?(block), 'retained context key')
check.call(right.instance_variable_get(:@context)[block].local_variable_get(:marker).equal?(marker), 'retained binding after compaction')
[original, klass.instance_method(:initialize)].each do |body|
  host = klass.allocate
  error = begin
    body.bind_call(host) { query { invoice { raise ArgumentError, 'DSL failure' } } }
    nil
  rescue => e
    [e.class.name, e.message]
  end
  check.call(error == ['ArgumentError', 'DSL failure'], 'DSL exception')
  check.call(host.query_str.include?('invoice'), 'partial output preserved')
end
check.call(info[:stats].call[:active_frames] == 0, 'exception cleanup')
subclass = Class.new(klass)
subclass.define_method(:evaluate) do |&given|
  GC.start; GC.compact
  @captured = given
  [@indents, @query_str, @variables, @fragments]
end
host = subclass.allocate
check.call(host.send(:initialize, &block) == [0, '', {}, {}], 'overridden evaluate observes prefix')
check.call(host.instance_variable_get(:@captured).equal?(block), 'override receives real block')
returned = -> do
  klass.new { return :nonlocal }
  :lost
end
check.call(returned.call == :nonlocal, 'DSL nonlocal return')
check.call(info[:stats].call[:active_frames] == 0, 'nonlocal cleanup')
result = klass.new { break :break_result }
check.call(result == :break_result, 'DSL break')
check.call(info[:stats].call[:active_frames] == 0, 'break cleanup')
fiber = Fiber.new { klass.new { Fiber.yield(:paused); query { invoice { line_items } } } }
check.call(fiber.resume == :paused, 'DSL fiber suspended')
check.call(info[:stats].call[:active_frames] == 1, 'suspended constructor rooted')
GC.start; GC.compact
check.call(fiber.resume.to_s.include?('line_items'), 'DSL fiber resumed')
check.call(info[:stats].call[:active_frames] == 0, 'fiber cleanup')
# An override replaces initialize from inside the selected call. Its current
# body must finish and future Class#new dispatch must see the replacement.
subclass.define_method(:evaluate) do |&given|
  self.class.define_method(:initialize) { @replacement = true }
  :selected_body
end
first = subclass.allocate
check.call(first.send(:initialize, &block) == :selected_body, 'active constructor finishes')
check.call(subclass.new.instance_variable_get(:@replacement), 'next constructor uses replacement')
check.call(info[:stats].call[:root_entries] > 10, 'native constructor exercised')
check.call([info, indent, predicates].all? { |unit| unit[:stats].call[:active_frames] == 0 }, 'all roots unlinked')
puts JSON.generate(checks: checks, stats: info[:stats].call)
