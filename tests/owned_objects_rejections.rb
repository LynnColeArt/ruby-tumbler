# frozen_string_literal: true
require_relative '../compiler/owned_runtime'
probes = {
  empty: '',
  builtin_class: 'class String; def value; 1; end; end',
  module: 'module M; def value; 1; end; end',
  nested: 'class A; class B; def value; 1; end; end; end',
  class_effect: 'class A; puts "side effect"; def value; 1; end; end',
  reopen: 'class A; def a; 1; end; end; class A; def b; 2; end; end',
  forward_parent: 'class A < B; def value; 1; end; end; class B; end',
  singleton: 'class A; def self.value; 1; end; end',
  super: 'class A; def value; super; end; end',
  reflection: 'class A; def value; self.class; end; end',
  core_send: 'class A; def value(x); x.upcase; end; end',
  constant: 'class A; def value; Missing.new; end; end',
  constant_write: 'class A; def value; Object.const_set(:A, 2); end; end',
  keywords: 'class A; def value(x: 1); x; end; end',
  setter: 'class A; def value(x); x.value = 1; end; end',
  protected: 'class A; protected; def value; 1; end; end',
  attribute: 'class A; attr_accessor :value; end',
  binding: 'class A; def value; binding; end; end',
  eval: 'class A; def value; eval("1"); end; end'
}
results = probes.to_h do |name, source|
  path = "/tmp/object-reject-#{name}.rb"
  File.write(path, source)
  begin
    Tumbler::OwnedBuild.run(path, '/tmp/object-reject-output', objects: true, live_bindings: true)
  rescue Tumbler::Unsupported => error
    [name, error.message]
  else
    raise "unsupported object source compiled: #{name}"
  end
end
# Existing single-receiver mode must still reject instance variables.
File.write('/tmp/object-legacy-ivar.rb', 'class A; def value; @value; end; end')
begin
  Tumbler::OwnedBuild.run('/tmp/object-legacy-ivar.rb', '/tmp/object-reject-output')
rescue Tumbler::Unsupported => error
  results[:legacy_ivar] = error.message
else
  raise 'legacy ivar source compiled'
end
puts JSON.generate(results)
