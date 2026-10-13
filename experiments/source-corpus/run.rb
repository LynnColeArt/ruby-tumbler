# frozen_string_literal: true
require 'json'
require 'fileutils'
require 'open3'

config = JSON.parse(ARGV.fetch(0))
FileUtils.cp_r('/opt/corpus-source', '/tmp/app')
Dir.chdir('/tmp/app')
stages = []
status = 0
[config['prepare_argv'], config.fetch('test_argv')].compact.each do |argv|
  testing = argv == config['test_argv']
  options = config['profile'] && testing ? '-W0 -r/tumbler/experiments/source-corpus/profile.rb' : '-W0'
  options += ' -r/tumbler/experiments/source-corpus/native_hana_boot.rb' if config['native_hana'] && testing
  if config['native_boot'] && testing
    raise 'invalid native boot path' unless config['native_boot'].match?(%r{\A/tumbler/[a-zA-Z0-9_./-]+\.rb\z})
    options += ' -r' + config['native_boot']
  end
  stdout, stderr, result = Open3.capture3({'RUBYOPT' => options}, *argv)
  stages << {argv: argv, stdout: stdout, stderr: stderr, exit_code: result.exitstatus}
  status = result.exitstatus || 1
  break unless result.success?
end
if config['profile']
  processes = Dir.glob('/tmp/corpus-profile-*.json').sort.map { |path| JSON.parse(File.read(path)) }
  unless processes.empty?
    profile = {processes: processes, scope: processes.first.fetch('scope')}
    %w[ruby_calls c_calls].each do |kind|
      rows = processes.flat_map { |process| process.fetch(kind) }.group_by { |row| row.except('calls') }
      merged = rows.map { |key, values| key.merge('calls' => values.sum { |row| row.fetch('calls') }) }
      profile[kind] = merged.sort_by { |row| [-row.fetch('calls'), row.values.map(&:to_s)] }
      profile['total_' + kind] = merged.sum { |row| row.fetch('calls') }
    end
    %w[process_allocated_objects process_collections].each do |key|
      profile[key] = processes.sum { |process| process.fetch(key) }
    end
  end
end
puts JSON.generate(stages: stages, profile: profile)
exit status
