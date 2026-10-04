# frozen_string_literal: true
require File.expand_path('config/environment', Dir.pwd)
require '/tumbler/compiler/class_loader'
source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/buffers.rb'
Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_OUTPUT_BUFFER_UNIT'), source: source)
