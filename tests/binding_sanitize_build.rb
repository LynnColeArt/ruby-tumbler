# frozen_string_literal: true
# Recompile the generated C adapter with instrumentation, preserving the exact
# method IR, manifest and loader proofs of the normal experimental build.
require_relative '../compiler/tumbler'
source, output = ARGV
valid = (source == 'build/binding-fixture/native-cache' && %w[build/binding-sanitizer build/binding-sanitizer-negative].include?(output)) ||
  (source == 'build/guard-fixture/selective-composed' && output == 'build/guard-sanitizer') ||
  (source == 'build/signature-fixture/cache' && output == 'build/signature-sanitizer') ||
  (source == 'build/block-signature-fixture/direct' && output == 'build/block-signature-sanitizer') ||
  (source == 'build/block-dispatch-fixture/direct' && output == 'build/block-dispatch-sanitizer')
raise 'unexpected paths' unless valid
FileUtils.mkdir_p(output)
%w[runtime.c methods.ll manifest.json expected.marshal].each { |name| FileUtils.cp("#{source}/#{name}", "#{output}/#{name}") }
if output.end_with?('-negative')
  runtime = File.read("#{output}/runtime.c")
  needle = 'payload->receiver = self;'
  raise 'negative control insertion mismatch' unless runtime.scan(needle).length == 1
  runtime.sub!(needle, needle + "\n        ((volatile unsigned char *)payload)[sizeof(*payload)] = 1;")
  File.write("#{output}/runtime.c", runtime)
end
build = Tumbler::Build.new
headers = %w[rubyhdrdir rubyarchhdrdir].flat_map { |key| ['-I', RbConfig::CONFIG.fetch(key)] }
flags = %w[-fsanitize=address,undefined -fno-omit-frame-pointer -mllvm -asan-stack=0]
build.command('clang', '-O1', '-fPIC', '-fvisibility=hidden', *flags, '-emit-llvm', '-c', *headers, "#{output}/runtime.c", '-o', "#{output}/runtime.bc")
build.command('llvm-link', "#{output}/runtime.bc", "#{output}/methods.ll", '-o', "#{output}/linked.bc")
build.command('opt', '-passes=default<O3>', '-S', "#{output}/linked.bc", '-o', "#{output}/optimized.ll")
build.command('clang', '-O3', '-fPIC', '-fuse-ld=lld', '-shared', *flags, '-fno-sanitize-link-runtime', '-lasan', '-lubsan', "#{output}/optimized.ll", '-o', "#{output}/tumbler_class.so")
puts JSON.generate(preload: '/usr/lib/libasan.so.8:/usr/lib/libubsan.so.1',
  scope: 'Generated C adapter instrumented with ASan heap/global checks and UBSan; ASan stack instrumentation disabled for noninstrumented CRuby exception unwinding. Original CRuby library and method LLVM IR are not instrumented.')
