# frozen_string_literal: true
require File.expand_path('config/environment', Dir.pwd)
require 'json'
require 'rack/mock'
require '/tumbler/experiments/rails/product_renderer'
require '/tumbler/compiler/class_loader'
directory, mode = ARGV
info = Tumbler::ClassLoader.install(directory, source: '/tumbler/experiments/rails/product_renderer.rb')
renderer = TumblerProductRenderer.new
original = info[:originals].fetch('render')
controller = ProductsController.new
controller.request = ActionDispatch::Request.new(Rack::MockRequest.env_for('http://www.example.com/products'))
view = controller.view_context
checks = 0
check = ->(condition, label) { raise label unless condition; checks += 1 }
['plain', '<script>alert(1)</script>', '" & < >', 'é水', '', "a\0b"].each do |name|
  product = Product.new(id: 1, name: name)
  before = TumblerClassNative.stats
  actual = renderer.render(view, product)
  expected = "<div>\n      #{view.link_to(product.name, view.product_path(product.id))}\n    </div>"
  check.call(actual == expected && actual.encoding == expected.encoding, 'exact original ERB row bytes/encoding')
  check.call(actual == original.bind_call(renderer, view, product), 'original staged renderer')
  check.call(actual.class == String && !actual.frozen?, 'fresh plain mutable output')
  check.call(TumblerClassNative.stats[:continuation_materialized] - before[:continuation_materialized] == (mode == 'native' ? 1 : 0), 'materialization after real Rails escaping')
end
ProductRow = Struct.new(:id, :name)
%i[mutate collect raise].each do |behavior|
  results = [true, false].map do |ruby|
    events = []
    fake = Object.new
    fake.define_singleton_method(:product_path) { |id| events << [:path, id]; '/products/1' }
    fake.define_singleton_method(:link_to) do |name, url|
      events << [:link, name.dup, url]
      name.replace('changed') if behavior == :mutate
      GC.start; GC.compact if behavior == :collect
      raise 'link callback exception' if behavior == :raise
      'escaped bytes'.html_safe
    end
    product = ProductRow.new(1, +'before')
    result = begin
      ruby ? original.bind_call(renderer, fake, product) : renderer.render(fake, product)
    rescue StandardError => error
      [error.class.name, error.message]
    end
    [result, events, product.name]
  end
  check.call(results[0] == results[1], "callback ordering/once #{behavior}")
end
check.call(TumblerClassNative.stats[:active_frames] == 0, 'all renderer frames cleaned')
puts JSON.generate(checks: checks, runtime: RUBY_DESCRIPTION, rails: Rails.version, stats: TumblerClassNative.stats)
