# frozen_string_literal: true

require File.expand_path('lib/legion/extensions/knowledge/version', __dir__)

Gem::Specification.new do |spec|
  spec.name          = 'lex-knowledge'
  spec.version       = Legion::Extensions::Knowledge::VERSION
  spec.authors       = ['Matthew Iverson']
  spec.email         = ['matt@iverson.io']

  spec.summary       = 'Document corpus ingestion and knowledge query pipeline for LegionIO'
  spec.description   = 'Document corpus ingestion and knowledge query pipeline for LegionIO'
  spec.homepage      = 'https://github.com/LegionIO/lex-knowledge'
  spec.license       = 'MIT'
  spec.required_ruby_version = '>= 3.4'

  spec.files         = Dir['lib/**/*', 'LICENSE', 'README.md']
  spec.require_paths = ['lib']
  spec.metadata['rubygems_mfa_required'] = 'true'

  spec.add_dependency 'docx',             '~> 0.13.3'
  spec.add_dependency 'legion-apollo',    '>= 0.5.15'
  spec.add_dependency 'legion-cache',     '>= 1.3.13'
  spec.add_dependency 'legion-crypt',     '>= 1.4.9'
  spec.add_dependency 'legion-data',      '>= 1.11.8'
  spec.add_dependency 'legion-json',      '>= 1.2.1'
  spec.add_dependency 'legion-logging',   '>= 1.3.3'
  spec.add_dependency 'legion-settings',  '>= 1.4.5'
  spec.add_dependency 'legion-transport', '>= 1.3.11'
  spec.add_dependency 'sequel',           '>= 5.70'
end
