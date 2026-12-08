source "https://rubygems.org"

ruby "3.4.2"

# Bundle edge Rails instead: gem "rails", github: "rails/rails", branch: "main"
gem "rails", "~> 8.0.5", ">= 8.0.5.2"

# The original asset pipeline for Rails [https://github.com/rails/sprockets-rails]
gem "sprockets-rails"

# Use sqlite3 as the database for Active Record
#gem "sqlite3", "~> 1.4"

# Use postgresql as the database for Active Record
gem "pg", "~> 1.5.7"

# Use the Puma web server [https://github.com/puma/puma]
gem "puma", ">= 5.0"

# Prevent stuck web requests from exhausting Puma threads/dyno memory.
gem "rack-timeout"

# Use JavaScript with ESM import maps [https://github.com/rails/importmap-rails]
gem "importmap-rails"

# Hotwire's SPA-like page accelerator [https://turbo.hotwired.dev]
gem "turbo-rails"

# Hotwire's modest JavaScript framework [https://stimulus.hotwired.dev]
gem "stimulus-rails"

# Build JSON APIs with ease [https://github.com/rails/jbuilder]
gem "jbuilder"
gem "json", "~> 2.19", ">= 2.19.9"

# Use Redis adapter to run Action Cable in production
# gem "redis", ">= 4.0.1"

# Use Kredis to get higher-level data types in Redis [https://github.com/rails/kredis]
# gem "kredis"

# Use Active Model has_secure_password [https://guides.rubyonrails.org/active_model_basics.html#securepassword]
gem "bcrypt", "~> 3.1.7"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data"

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# Use Active Storage variants [https://guides.rubyonrails.org/active_storage_overview.html#transforming-images]
# gem "image_processing", "~> 1.2"

gem "sassc"
gem "font-awesome-sass"
# Postgresql FullTextSearch
gem "pg_search", "~> 2.3"
# View Components
gem "view_component", "~> 4.14"
# pagination
gem "pagy", "~> 8.4"
# Amazon
gem "aws-sdk-s3"
gem "nokogiri"
gem 'selenium-webdriver'

group :development, :test do
  gem "debug"
  gem "rdoc"
  gem "irb"
  gem "dotenv-rails"
end

group :development do
  # Use console on exceptions pages [https://github.com/rails/web-console]
  gem "web-console"
  gem "whenever", require: false
  gem 'ruby-lsp', require: false
  gem 'rubocop', require: false
  #gem "certified"

  # Add speed badges [https://github.com/MiniProfiler/rack-mini-profiler]
  # gem "rack-mini-profiler"

  # Speed up commands on slow machines / big apps [https://github.com/rails/spring]
  # gem "spring"
end

group :test do
  # Use system testing [https://guides.rubyonrails.org/testing.html#system-testing]
  gem "capybara"
end

gem "dockerfile-rails", ">= 1.6", :group => :development
#gem "certified", :group => :production

gem "tailwindcss-rails", "~> 4.2"
gem "prawn", "~> 2.5"
gem "pdf-reader", "~> 2.14"
gem "roo", "~> 3.0"
