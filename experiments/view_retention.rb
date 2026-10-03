# frozen_string_literal: true
require 'json'
require 'weakref'
require 'objspace'
require_relative 'byte_views'
base, implementation, source_mode = ARGV
source_mode ||= 'mutable'
require File.expand_path('tumbler_native.so', File.join(base, implementation == 'materialized' ? 'materialized' : 'native'))
operation = implementation == 'ruby' ? method(:window_copy) : TumblerNative.method(:window_copy)
def produce(operation, source_mode)
  source = 'x' * (8 * 1024 * 1024)
  source.freeze if source_mode == 'frozen'
  [WeakRef.new(source), operation.call(source, 16, 65_536)]
end
# Warm all paths before measuring persistent object storage.
operation.call('x' * 128, 1, 64)
5.times { GC.start; GC.compact }
before = ObjectSpace.memsize_of_all
reference, output = produce(operation, source_mode)
5.times { GC.start; GC.compact }
after = ObjectSpace.memsize_of_all
raise 'wrong escaping bytes' unless output.bytesize == 65_536 && output.getbyte(0) == 120
puts JSON.generate({ implementation: implementation, source_mode: source_mode, runtime: RUBY_DESCRIPTION,
  input_bytes: 8 * 1024 * 1024, output_bytes: output.bytesize,
  source_object_alive_after_gc: !!reference.weakref_alive?, output_object_storage_bytes: ObjectSpace.memsize_of(output),
  retained_object_storage_delta_bytes: after - before,
  metric: 'ObjectSpace.memsize_of_all delta after GC; includes internal backing owners; not process RSS' })
