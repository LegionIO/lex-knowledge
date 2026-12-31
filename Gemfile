# frozen_string_literal: true

source 'https://rubygems.org'
gemspec

# Compile against the preview ABI instead of loading the precompiled SQLite extension.
gem 'sqlite3', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?

group :development do
  gem 'rspec', '~> 3.0'
  gem 'rubocop', '~> 1.0'
  gem 'rubocop-legion', '~> 0.1'
end
