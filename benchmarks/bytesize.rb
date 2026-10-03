# frozen_string_literal: true

ARGV[3] ||= "50000"
ARGV[4] = "bytesize"
load File.expand_path("output.rb", __dir__)
