# frozen_string_literal: true

require_relative 'lib/legion/cache/version'

Gem::Specification.new do |spec|
  spec.name = 'legion-cache'
  spec.version       = Legion::Cache::VERSION
  spec.authors       = ['Esity']
  spec.email         = ['matthewdiverson@gmail.com']

  spec.summary       = 'Wraps both the redis and dalli gems to make a consistent interface for accessing cached objects'
  spec.description   = 'A Wrapper class for the LegionIO framework to interface with both Memcached and Redis for caching purposes'
  spec.homepage      = 'https://github.com/LegionIO/legion-cache'
  spec.license       = 'Apache-2.0'
  spec.require_paths = ['lib']
  spec.required_ruby_version = '>= 3.4'
  spec.files = `git ls-files -z`.split("\x0").reject { |f| f.match(%r{^(test|spec|features)/}) }
  spec.extra_rdoc_files = %w[README.md LICENSE CHANGELOG.md]
  spec.metadata = {
    'bug_tracker_uri'       => 'https://github.com/LegionIO/legion-cache/issues',
    'changelog_uri'         => 'https://github.com/LegionIO/legion-cache/blob/main/CHANGELOG.md',
    'documentation_uri'     => 'https://github.com/LegionIO/legion-cache',
    'homepage_uri'          => 'https://github.com/LegionIO/LegionIO',
    'source_code_uri'       => 'https://github.com/LegionIO/legion-cache',
    'wiki_uri'              => 'https://github.com/LegionIO/legion-cache/wiki',
    'rubygems_mfa_required' => 'true'
  }

  spec.add_dependency 'concurrent-ruby', '>= 1.2'
  spec.add_dependency 'connection_pool', '>= 2.5.4'
  spec.add_dependency 'dalli', '>= 3.0', '< 5.0'
  spec.add_dependency 'legion-logging', '>= 1.5.0'
  spec.add_dependency 'legion-settings', '>= 1.3.12'
  spec.add_dependency 'redis', '>= 5.4.1', '< 7.0'
  spec.add_dependency 'redis-clustering', '>= 5.4.1', '< 7.0'
end
