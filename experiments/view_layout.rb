# frozen_string_literal: true
require_relative '../compiler/tumbler'
base = File.expand_path(ARGV.fetch(0))
native, aligned = File.join(base, 'native'), File.join(base, 'aligned')
FileUtils.mkdir_p(aligned)
builder = Tumbler::Build.new
builder.compile(File.expand_path('byte_views.rb', __dir__), native) unless File.exist?(File.join(native, 'optimized.ll'))
# Reuse exactly the same optimized IR, changing only backend loop alignment.
ir = File.join(native, 'optimized.ll')
builder.command('clang', '-O3', '-fPIC', '-falign-loops=32', '-fuse-ld=lld', '-shared', ir,
                '-o', File.join(aligned, 'tumbler_native.so'))
manifest = JSON.parse(File.read(File.join(native, 'manifest.json')))
manifest['native_backend_flags'] = ['-O3', '-fPIC', '-falign-loops=32', '-fuse-ld=lld', '-shared']
manifest['optimized_ir_sha256'] = Digest::SHA256.file(ir).hexdigest
File.write(File.join(aligned, 'manifest.json'), JSON.pretty_generate(manifest) + "\n")
puts "Built #{aligned}/tumbler_native.so from #{ir}"
