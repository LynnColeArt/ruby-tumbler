# frozen_string_literal: true
# Source-only analysis: never require or eval external application code here.
require '/tumbler/compiler/owned_runtime'
require 'stringio'

root = '/source'
files = ARGV.flat_map { |dir| Dir.glob("#{root}/#{dir}/**/*.rb") }.sort.uniq
report = {ruby: RUBY_DESCRIPTION, prism: Prism::VERSION, files: [], methods: [],
          nodes: Hash.new(0), sends: Hash.new(0), blocks: 0, block_parameters: 0,
          scopes: [], compiler_sha256: {}}
Dir.glob('/tumbler/compiler/*.rb').sort.each do |path|
  report[:compiler_sha256][File.basename(path)] = Digest::SHA256.file(path).hexdigest
end
files.each_with_index do |path, index|
  relative = path.delete_prefix(root + '/')
  parsed = Prism.parse_file(path)
  entry = {path: relative, sha256: Digest::SHA256.file(path).hexdigest,
           syntax: parsed.success?, full_native_build: false}
  report[:files] << entry
  unless parsed.success?
    entry[:status] = 'syntax_error'
    entry[:parse_errors] = parsed.errors.map { |e| {line: e.location.start_line, message: e.message} }
    next
  end
  begin
    original_stdout = $stdout
    captured = StringIO.new
    $stdout = captured
    Tumbler::OwnedBuild.run(path, "/tmp/corpus-build-#{index}", objects: true, live_bindings: true)
    entry[:full_native_build] = true
    entry[:status] = 'compiled'
    entry[:manifest] = JSON.parse(captured.string.lines.last)
  rescue Tumbler::Unsupported => e
    entry[:status] = 'unsupported'
    entry[:reason] = e.message.sub(root + '/', '')
  rescue StandardError => e
    entry[:status] = 'compiler_failure'
    entry[:reason] = "#{e.class}: #{e.message}"
  ensure
    $stdout = original_stdout
  end
  visit = lambda do |node, scopes|
    report[:nodes][node.type] += 1
    if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
      name = node.constant_path.location.slice
      scopes = scopes + [name]
      ivars = []
      collect = lambda do |child|
        next if child.is_a?(Prism::ClassNode) || child.is_a?(Prism::ModuleNode)
        if child.is_a?(Prism::InstanceVariableReadNode) || child.is_a?(Prism::InstanceVariableWriteNode)
          ivars << child.name.to_s
        end
        child.compact_child_nodes.each { |nested| collect.call(nested) }
      end
      node.compact_child_nodes.each { |child| collect.call(child) }
      report[:scopes] << {path: relative, line: node.location.start_line,
                         name: scopes.join('::'), kind: node.type, ivars: ivars.uniq.sort}
    end
    if node.is_a?(Prism::CallNode)
      report[:sends][node.name] += 1
      report[:blocks] += 1 if node.block
    end
    if node.is_a?(Prism::DefNode)
      row = {path: relative, line: node.location.start_line, owner: scopes.join('::'),
             name: node.name.to_s, singleton: !node.receiver.nil?,
             source_sha256: Digest::SHA256.hexdigest(node.location.slice),
             isolated_frontend_accepted: false}
      report[:block_parameters] += 1 if node.parameters&.block
      # A diagnostic extraction only. Lexical owner/loading and call graph are
      # deliberately NOT claimed to be reproduced by this synthetic wrapper.
      header = File.readlines(path).first(2).select { |line| line.match?(/\A#.*(?:coding|encoding|frozen_string_literal)/) }.join
      target = '/tmp/corpus-method.rb'
      File.write(target, header + "\nclass CorpusProbe\n" + node.location.slice + "\nend\n")
      front = Tumbler::OwnedFrontend.new(target)
      begin
        methods = front.compile
        row[:isolated_frontend_accepted] = true
        row[:empty_body] = node.body.nil?
        row[:ir_operations] = Hash.new(0)
        walk_ir = lambda do |value|
          if value.is_a?(Hash)
            row[:ir_operations][value[:op]] += 1 if value[:op]
            value.each_value { |child| walk_ir.call(child) }
          elsif value.is_a?(Array)
            value.each { |child| walk_ir.call(child) }
          end
        end
        walk_ir.call(methods.first[:body])
      rescue Tumbler::Unsupported => e
        row[:reason] = (front.rejected.first&.fetch(:reason) || e.message).sub(target, relative)
      rescue StandardError => e
        row[:compiler_failure] = "#{e.class}: #{e.message}"
      end
      report[:methods] << row
    end
    node.compact_child_nodes.each { |child| visit.call(child, scopes) }
  end
  visit.call(parsed.value, [])
end
report[:scope] = 'Unchanged production .rb files receive real native-build attempts. Isolated method frontend acceptance is diagnostic only: no installation, execution, transitive dependency proof, or application compatibility claim.'
puts JSON.generate(report)
