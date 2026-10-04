# frozen_string_literal: true
# Untimed FileHandler probes: instrumentation changes File.file?'s method identity.
require 'json'
require File.expand_path('config/environment.rb', Dir.pwd)

module TumblerStaticProbe
  def file?(path)
    Thread.current[:tumbler_file_probes]&.push(path)
    super
  end
end
File.singleton_class.prepend(TumblerStaticProbe)
handler = ActionDispatch::FileHandler.new(Rails.root.join('public').to_s)
results = {}
checks = 0
%w[/products /products/1 /icon.png /missing.css].each do |path|
  Thread.current[:tumbler_file_probes] = []
  found = handler.send(:find_file, path, accept_encoding: [])
  files = Thread.current[:tumbler_file_probes]
  expected = if path.start_with?('/products')
    [path, "#{path}.html", "#{path}/index.html"].flat_map { |p| ["#{p}.br", "#{p}.gz", p] }
  elsif path == '/icon.png'
    [path]
  else
    ["#{path}.br", "#{path}.gz", path]
  end
  relative = files.map { |file| file.delete_prefix(Rails.root.join('public').to_s) }
  raise "probe sequence mismatch #{path}: #{relative}" unless relative == expected
  checks += 1
  raise "static result mismatch #{path}" unless (path == '/icon.png') == !!found
  checks += 1
  results[path] = {file_checks: files.length, paths: relative, found: found}
end
puts JSON.generate(ruby: RUBY_DESCRIPTION, rails: Rails.version, checks: checks,
  diagnostic_only: true, scope: 'FileHandler lookup only; no HTTP or CPU comparison', results: results)
