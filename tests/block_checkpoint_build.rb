# frozen_string_literal: true
require_relative '../compiler/tumbler'
source = 'build/block-dispatch-fixture/direct'
output = ARGV.fetch(0)
raise 'unexpected output' unless %w[build/block-checkpoint build/block-checkpoint-negative].include?(output)
FileUtils.mkdir_p(output)
%w[runtime.c methods.ll manifest.json expected.marshal].each { |name| FileUtils.cp("#{source}/#{name}", "#{output}/#{name}") }
text = File.read("#{output}/runtime.c")
needle = 'argv[argc++] = keywords;'
raise 'checkpoint insertion differs' unless text.scan(needle).length == 1
text.sub!(needle, needle + '\nif (send->forwarded_block) rb_funcall(rb_mKernel, rb_intern("__tumbler_after_keywords"), 0);'.gsub('\\n', "\n"))
if output.end_with?('-negative')
  check = 'private_sender = private_sender && (NIL_P(passed_block) || CLASS_OF(passed_block) == rb_cProc);'
  raise 'negative insertion differs' unless text.scan(check).length == 1
  text.sub!(check, '(void)private_sender; /* deliberately omit post-allocation identity check */')
end
File.write("#{output}/runtime.c", text)
build = Tumbler::Build.new
headers = %w[rubyhdrdir rubyarchhdrdir].flat_map { |key| ['-I', RbConfig::CONFIG.fetch(key)] }
build.command('clang', '-O1', '-fPIC', '-fvisibility=hidden', '-emit-llvm', '-c', *headers, "#{output}/runtime.c", '-o', "#{output}/runtime.bc")
build.command('llvm-link', "#{output}/runtime.bc", "#{output}/methods.ll", '-o', "#{output}/linked.bc")
build.command('opt', '-passes=default<O3>', '-S', "#{output}/linked.bc", '-o', "#{output}/optimized.ll")
build.command('clang', '-O3', '-fPIC', '-fuse-ld=lld', '-shared', "#{output}/optimized.ll", '-o', "#{output}/tumbler_class.so")
puts JSON.generate(output: output, mutation: 'injected Ruby callback after keyword Hash allocation; earlier arguments not replayed', negative: output.end_with?('-negative'))
