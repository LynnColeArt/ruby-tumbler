# frozen_string_literal: true
# Analyze unchanged files and isolated method source; acceptance is not integration.
require '/tumbler/compiler/tumbler'
files = Dir.glob('app/**/*.rb').sort
report = {ruby: RUBY_DESCRIPTION, prism: Prism::VERSION, files: [], methods: []}
files.each do |path|
  begin
    Tumbler::Frontend.new(path).compile
    report[:files] << {path: path, accepted: true}
  rescue Tumbler::Unsupported => e
    report[:files] << {path: path, accepted: false, reason: e.message}
  end
  parsed = Prism.parse_file(path)
  raise "Parse failure #{path}" unless parsed.success?
  nodes = [parsed.value]
  until nodes.empty?
    node = nodes.shift
    nodes.concat(node.compact_child_nodes)
    next unless node.is_a?(Prism::DefNode)
    target = "/tmp/method.rb"
    File.write(target, "\n" * (node.location.start_line - 1) + node.location.slice + "\n")
    entry = {path: path, line: node.location.start_line, name: node.name, accepted: false}
    begin
      methods = Tumbler::Frontend.new(target).compile
      entry[:accepted] = true
      entry[:integer_candidate] = Tumbler::IntegerFastPath.new(methods.first, 0).eligible?
      entry[:empty_body] = node.body.nil?
    rescue Tumbler::Unsupported => e
      entry[:reason] = e.message.sub(target, path)
    end
    report[:methods] << entry
  end
end
puts JSON.generate(report)
