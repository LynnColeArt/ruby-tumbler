# frozen_string_literal: true
require 'json'
require_relative 'predicate_fixture'
require_relative '../compiler/class_loader'
require_relative '../compiler/class_methods'
require_relative '../compiler/owned_runtime'
source = File.expand_path('predicate_fixture.rb', __dir__)
front = Tumbler::ClassFrontend.new(source, owner: 'PredicateFixture::Helpers')
accepted = front.compile.map { |m| m[:name] }
raise 'unsafe block accepted' unless accepted.sort == %w[detected rejected selected]
raise 'missing explicit rejections' unless front.rejected.map { |m| m[:name] }.sort == %w[captured effectful forwarded nonlocal partial]
begin
  Tumbler::OwnedFrontend.new(source, owner: 'PredicateFixture::Helpers').compile
  raise 'module support accidentally entered standalone frontend'
rescue Tumbler::Unsupported
end

# A rescue-bearing method has a BeginNode body, not a StatementsNode. It must
# remain supported by the owned frontend and explicitly rejected by this class
# frontend, never crash the new terminal-region classifier.
path = "/tmp/tumbler-rescue-body-#{Process.pid}.rb"
File.write(path, "class RescueBodyProbe\n def value(input)\n input\n rescue StandardError\n nil\n end\nend\n")
begin
  Tumbler::ClassFrontend.new(path).compile
  raise 'rescue unexpectedly accepted by class frontend'
rescue Tumbler::Unsupported
end
raise 'owned rescue body regressed' unless Tumbler::OwnedFrontend.new(path).compile.length == 1
[
  ["class BlockRescueProbe\n def value(args)\n args.reject do |arg|\n arg.is_a?(Object)\n rescue StandardError\n false\n end\n end\nend\n", nil],
  ["class ClassRescueProbe\n def value(input)\n input\n end\n rescue StandardError\nend\n", nil],
  ["module ModuleRescueProbe\n def value(input)\n input\n end\n rescue StandardError\nend\n", 'ModuleRescueProbe']
].each do |code, owner|
  File.write(path, code)
  begin
    Tumbler::ClassFrontend.new(path, owner: owner).compile
    raise 'rescue region unexpectedly accepted'
  rescue Tumbler::Unsupported
  end
end
File.unlink(path)

# Verify that opaque literal operands cannot masquerade as ISeq metadata.
fake = ['YARVInstructionSequence/SimpleDataFormat', 3, 3, 1, {}, 'block', 'file-a', '/file-a', 1, :block, [], {}, [], [[:putnil], [:leave]]]
changed = Marshal.load(Marshal.dump(fake))
changed[6], changed[7] = 'file-b', '/file-b'
raise 'block paths not normalized' unless Tumbler::VMBody.canonical(fake) == Tumbler::VMBody.canonical(changed)
%i[putobject duparray duphash].each do |op|
  raise 'literal operand was normalized' if Tumbler::VMBody.canonical([op, fake]) == Tumbler::VMBody.canonical([op, changed])
end
changed[13] = [[:putobject, true], [:leave]]
raise 'changed instructions normalized away' if Tumbler::VMBody.canonical(fake) == Tumbler::VMBody.canonical(changed)

original = PredicateFixture::Helpers.instance_method(:selected)
PredicateFixture::Helpers.module_eval("def selected(args)\n args.reject { |arg| arg.is_a?(Target) }\nend", source, original.source_location[1])
begin
  Tumbler::ClassLoader.install(ARGV.fetch(0), source: source)
  raise 'changed nested block installed'
rescue RuntimeError => error
  raise unless error.message == 'changed body/owner: selected'
end
PredicateFixture::Helpers.define_method(:selected, original)
PredicateFixture::Helpers.send(:private, :selected)
info = Tumbler::ClassLoader.install(ARGV.fetch(0), source: source)
raise 'restored original failed to install' unless PredicateFixture::Host.new.send(:selected, [nil]) == []
puts JSON.generate(checks: 15, accepted: accepted, rejected: front.rejected)
