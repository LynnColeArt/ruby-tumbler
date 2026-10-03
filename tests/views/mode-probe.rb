# frozen_string_literal: true
require 'json'
require 'objspace'
require 'weakref'
directory, mode = ARGV
require File.join(directory, 'tumbler_native.so')
text = File.read(JSON.parse(File.read(File.join(directory, 'manifest.json'))).fetch('source'))
original = Object.new.extend(Module.new { module_eval(text) })
normalize = lambda do |value|
  case value
  when String then [value.bytes, value.encoding.name, value.frozen?, value.valid_encoding?]
  when Array then value.map { |child| normalize.call(child) }
  else value
  end
end
outcome = lambda do |receiver, name, *args|
  normalize.call(receiver.public_send(name, *args))
rescue NoMethodError => error
  [error.class, error.name, error.args]
rescue StandardError => error
  [error.class, error.message]
end
count = 0
['', 'abc', 'é世界', "\x00\xff".b, 'abc'.encode('UTF-16LE'), 'abc'.encode('ISO-2022-JP')].each do |input|
  [-9, -1, 0, 1, 9].product([-1, 0, 1, 99]).each do |offset, length|
    %i[window_copy window_alias window_sum window_repeated_sum window_nested_length].each do |name|
      expected = outcome.call(original, name, input, offset, length)
      actual = outcome.call(TumblerNative, name, input, offset, length)
      raise "different #{mode}/#{name} #{[input, input.encoding, offset, length].inspect}: #{expected.inspect} / #{actual.inspect}" unless expected == actual
      count += 1
    end
  end
end
GC.stress = true
%i[window_copy window_alias].each do |name|
  raise 'GC output mismatch' unless outcome.call(original, name, +'é世界', 1, 3) == outcome.call(TumblerNative, name, +'é世界', 1, 3)
  count += 1
end
GC.stress = false
pattern = (0..255).to_a.pack('C*')
input = pattern * 256
raise 'unsigned 32-bit reduction incorrect' unless TumblerNative.window_sum(input, 0, 65_536) == 8_355_840
count += 1
raise 'maximum sum overflowed' unless TumblerNative.window_sum("\xff".b * 65_536, 0, 65_536) == 16_711_680
count += 1
puts JSON.generate({ mode: mode, count: count, passed: true })
