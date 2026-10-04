require File.expand_path('config/environment.rb', Dir.pwd)
raise 'fixture must use production' unless Rails.env.production?
User.create!(email_address: 'probe@example.test', password: 'tumbler-password')
100.times { |i| Product.create!(name: "Product #{i}") }
puts "Prepared #{Product.count} products and local fixture user"
