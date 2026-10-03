# frozen_string_literal: true

ARGV[3] ||= '50000'
ARGV[4] = 'call_fusion'
load File.expand_path('request.rb', __dir__)
