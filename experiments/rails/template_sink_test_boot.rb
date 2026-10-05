# frozen_string_literal: true
require '/tmp/store/config/environment'
require '/tumbler/compiler/template_sinks'
source = Gem::Specification.find_by_name('actionview').full_gem_path + '/lib/action_view/helpers/tag_helper.rb'
Tumbler::ClassLoader.install(ENV.fetch('TUMBLER_TEMPLATE_UNIT'), source: source)
Tumbler::TemplateSinks.install(ENV.fetch('TUMBLER_TEMPLATE_PLAN'))
