# frozen_string_literal: true

source 'https://rubygems.org'

gemspec
group :test do
  gem 'rake'
  gem 'rspec'
  gem 'rspec_junit_formatter'
  gem 'rubocop'
  gem 'rubocop-legion'
  gem 'sequel', '>= 5.70'
  gem 'simplecov'
  # Compile for the preview ABI while keeping stable Ruby installs unchanged.
  gem 'sqlite3', '>= 2.0', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?
end
