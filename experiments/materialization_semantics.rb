# frozen_string_literal: true

require 'json'
require 'objspace'
require 'weakref'
require_relative 'materialization'
if ARGV[0]
  require File.expand_path('tumbler_native.so', ARGV[0])
  manifest = JSON.parse(File.read(File.join(ARGV[0], 'manifest.json')))
end

checks = []
def check(checks, name, expected, actual, summarize: false)
  raise "#{name}: #{actual.inspect} != #{expected.inspect}" unless expected == actual
  checks << (summarize ? { name: name, passed: true } : { name: name, expected: expected, actual: actual })
end

def properties(value)
  [value.bytes, value.encoding.name, value.valid_encoding?, value.frozen?, value.class.name]
end

# Evidence for the initial guard domain, not a proof for arbitrary Ruby values.
values = ['', 'ascii', 'é', '世界', "a\0b", 'x' * 22, 'x' * 4096]
values.product(values).each_with_index do |(title, text), index|
  expected = properties(staged_page(title, text))
  check(checks, "pure staged/flat #{index}", expected, properties(flat_page(title, text)), summarize: true)
  if ARGV[0]
    %i[staged_page flat_page].each do |name|
      check(checks, "native #{name} #{index}", expected, properties(TumblerNative.public_send(name, title, text)), summarize: true)
    end
  end
end

title = +'before'
changer = Object.new
changer.define_singleton_method(:to_s) { title.replace('after'); 'body' }
staged = staged_page(title, changer)
title.replace('before')
flat = flat_page(title, changer)
check(checks, 'snapshot before later mutation', '<h1>before</h1><p>body</p>', staged)
check(checks, 'naive flatten changes snapshot', '<h1>after</h1><p>body</p>', flat)
if ARGV[0]
  title.replace('before')
  check(checks, 'compiled staged snapshot', staged, TumblerNative.staged_page(title, changer))
  title.replace('before')
  check(checks, 'compiled flat follows its distinct source semantics', flat, TumblerNative.flat_page(title, changer))
end

counter = Object.new
count = 0
counter.define_singleton_method(:to_s) { count += 1; count.to_s }
fragment = "<p>#{counter}</p>"
reused = fragment + fragment
check(checks, 'conversion shared through local', ['<p>1</p><p>1</p>', 1], [reused, count])
count = 0
repeated = "<p>#{counter}</p><p>#{counter}</p>"
check(checks, 'naive inlining repeats conversion', ['<p>1</p><p>2</p>', 2], [repeated, count])

log = []
text = Object.new
text.define_singleton_method(:to_s) { log << :converted; 'body' }
bad_title = 'x'.encode('UTF-16LE')
begin
  staged_page(bad_title, text)
  raise 'expected encoding failure'
rescue Encoding::CompatibilityError
  check(checks, 'staged encoding error precedes later conversion', [], log.dup)
end
log.clear
begin
  flat_page(bad_title, text)
  raise 'expected encoding failure'
rescue Encoding::CompatibilityError
  check(checks, 'naive flatten moves encoding error after conversion', [:converted], log.dup)
end
if ARGV[0]
  { staged_page: [], flat_page: [:converted] }.each do |name, expected|
    log.clear
    begin
      TumblerNative.public_send(name, bad_title, text)
      raise 'expected native encoding failure'
    rescue Encoding::CompatibilityError
      check(checks, "compiled #{name} encoding failure order", expected, log.dup)
    end
  end
end

# Dead results can still raise: object liveness is not a license to erase effects.
def unused_fragment(value)
  discarded = "<p>#{value}</p>"
  'done'
end
begin
  unused_fragment(bad_title)
  raise 'expected unused fragment encoding failure'
rescue Encoding::CompatibilityError
  checks << { name: 'unused fragment still raises', expected: 'Encoding::CompatibilityError', actual: 'Encoding::CompatibilityError' }
end

value = +'value'
first = "<p>#{value}</p>"
alias_of_first = first
second = "<p>#{value}</p>"
check(checks, 'aliases share identity', true, first.equal?(alias_of_first))
check(checks, 'equal bytes do not imply same allocation', [true, false], [first == second, first.equal?(second)])

# Proposed metadata-only lowering also needs a builtin method guard.
def staged_size(title, text)
  header = "<h1>#{title}</h1>"
  body = "<p>#{text}</p>"
  header.bytesize + body.bytesize
end
check(checks, 'byte length can be computed from pieces in the pure case', 23, staged_size('abc', 'body'))
saved_bytesize = String.instance_method(:bytesize)
begin
  String.define_method(:bytesize) { 100 }
  check(checks, 'redefined bytesize invalidates metadata shortcut', 200, staged_size('abc', 'body'))
ensure
  String.define_method(:bytesize, saved_bytesize)
end

# Streaming a prefix changes external effects if a later operation fails.
erroring = Object.new
erroring.define_singleton_method(:to_s) { raise 'body failed' }
atomic_output = []
begin
  atomic_output << staged_page('title', erroring)
rescue RuntimeError
end
check(checks, 'whole output failure emits no prefix', [], atomic_output)
streamed_output = []
begin
  streamed_output << '<h1>title</h1>'
  streamed_output << "<p>#{erroring}</p>"
rescue RuntimeError
end
check(checks, 'naive streaming exposes prefix before failure', ['<h1>title</h1>'], streamed_output)

# A runtime descriptor can retain much more memory than an eager tiny result.
# This is a retention demonstration, not a process RSS benchmark.
def retention_case(deferred)
  source = 'x' * (8 * 1024 * 1024)
  weak = WeakRef.new(source)
  result = deferred ? [source, 0, 1] : source.byteslice(0, 1)
  [result, weak]
end
eager, eager_weak = retention_case(false)
deferred, deferred_weak = retention_case(true)
GC.start
GC.compact
check(checks, 'tiny eager slice releases large source', false, !!eager_weak.weakref_alive?)
check(checks, 'deferred slice descriptor retains large source', true, !!deferred_weak.weakref_alive?)
retention = {
  source_bytes: deferred.first.bytesize,
  eager_result_storage_bytes: ObjectSpace.memsize_of(eager),
  descriptor_storage_bytes: ObjectSpace.memsize_of(deferred),
  retained_source_storage_bytes: ObjectSpace.memsize_of(deferred.first)
}
puts JSON.pretty_generate({ schema_version: 1, runtime: RUBY_DESCRIPTION,
  compiler_manifest: manifest, checks: checks, count: checks.length, retention: retention })
