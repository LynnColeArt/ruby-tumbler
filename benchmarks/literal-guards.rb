# frozen_string_literal: true

ARGV[0] = File.join(ARGV.fetch(0), ARGV.fetch(1))
ARGV[3] ||= '3000000'
ARGV[4] = 'literal_guards'
load File.expand_path('output.rb', __dir__)
