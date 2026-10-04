# frozen_string_literal: true
require File.expand_path('config/environment.rb', Dir.pwd)
Rails.application.eager_load!
require '/tumbler/compiler/class_loader'
dispatch = ENV['TUMBLER_DISPATCH_TEST'] == '1'
entry = ENV['TUMBLER_ENTRY_TEST'] == '1'
boundary = ENV['TUMBLER_BOUNDARY_TEST'] == '1'
boundary_units = ENV.fetch('TUMBLER_BOUNDARY_UNITS', '/tumbler/build/rails-boundary')
Tumbler::ClassLoader.install(boundary ? "#{boundary_units}/controller-combined" : entry ? '/tumbler/build/rails-entry/controller-rooted' : dispatch ? '/tumbler/build/rails-dispatch/controller-direct' : '/tumbler/build/rails-class/controller',
  source: Rails.root.join('app/controllers/products_controller.rb').to_s)
raise 'private visibility lost' unless ProductsController.private_method_defined?(:set_product) && ProductsController.private_method_defined?(:product_params)
raise 'wrong native action coverage' unless ProductsController.instance_method(:index).source_location.nil?
Tumbler::ClassLoader.install(boundary ? "#{boundary_units}/tag-combined" : entry ? '/tumbler/build/rails-entry/tag-rooted' : dispatch ? '/tumbler/build/rails-dispatch/tag-fused-direct' : '/tumbler/build/rails-class/tag-fused',
  source: Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb')
