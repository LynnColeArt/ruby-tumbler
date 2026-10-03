# frozen_string_literal: true

require_relative '../compiler/tumbler'
directory = File.expand_path(ARGV.fetch(0))
FileUtils.mkdir_p(directory)
source = File.join(directory, 'request-source.rb')
files = %w[request_kernels.rb request_calls.rb].map { |name| File.join(__dir__, name) }
File.write(source, files.map { |path| File.read(path) }.join("\n"))
Tumbler::Build.new.compile(source, directory)
