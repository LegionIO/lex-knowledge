# frozen_string_literal: true

require 'bundler/setup'
require 'legion/json'
require 'legion/settings'
require 'tmpdir'
require 'fileutils'

module Legion
  module Extensions
    # Capture host declarations without making the standalone suite depend on LegionIO.
    module Definitions
      def definition(name, **fields)
        @definitions ||= {}
        @definitions[name] = fields
      end

      def definition_for(name, **)
        @definitions.fetch(name)
      end
    end

    module Helpers
      module Lex; end
      module LLM; end
      module Knowledge; end
    end

    module Core; end
  end

  module Extensions
    module Actors
      class Every; end
      class Subscription; end
    end
  end
end

module Legion
  module Runner
    # Model the host Runner.run boundary used by actor dispatch.
    def self.run(runner_class:, function:, args: nil, **opts)
      args = opts if args.nil?
      raise 'No Function defined' if function.nil?

      klass = runner_class.is_a?(String) ? Kernel.const_get(runner_class, false) : runner_class
      klass.public_send(function, **args)
    end
  end
end

require 'legion/extensions/knowledge'

RSpec.shared_context 'an identified Knowledge process' do
  let(:process_identity) { { db_principal_id: 41, db_identity_id: 73, canonical_name: 'reader' } }

  before do
    stub_const('Legion::Identity::Process', Module.new)
    allow(Legion::Identity::Process).to receive(:db_principal_id) { process_identity[:db_principal_id] }
    allow(Legion::Identity::Process).to receive(:db_identity_id) { process_identity[:db_identity_id] }
    allow(Legion::Identity::Process).to receive(:canonical_name) { process_identity[:canonical_name] }
  end
end

RSpec.shared_context 'a corpus writer' do
  let(:writes) { [] }

  def document_embedding(index:, dimensions:, **)
    space = { provider: 'fixture', model: 'test', instance: 'local', task: 'document',
              identity_source: 'instance', model_revision: nil, space_id: 'a' * 64,
              prefixes: { document: '', query: '' }, normalization: 'none', dimensions: dimensions }
    { index: index, vector: Array.new(dimensions, index + 0.5), embedding_provenance: space }
  end

  before do
    stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new)
    allow(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:handle_ingest) do |**payload|
      writes << payload
      { success: true, entry_id: writes.size }
    end
    stub_const('Legion::LLM', Module.new)
    stub_const('Legion::LLM::LLMError', Class.new(StandardError))
    allow(Legion::LLM).to receive(:embed_batch)
    allow(Legion::LLM).to receive(:structured)
    allow(Legion::Extensions::Knowledge::Runners::Ingest).to receive(:llm_embed_batch) do |texts, dimensions:, **|
      texts.each_index.map { |index| document_embedding(index: index, dimensions: dimensions) }.reverse
    end
  end
end

RSpec.configure do |config|
  config.around do |example|
    previous = Legion::Settings[:extensions][:knowledge]
    Dir.mktmpdir do |directory|
      Legion::Settings[:extensions][:knowledge] = Legion::Extensions::Knowledge.default_settings.merge(manifest_directory: directory)
      example.run
    end
  ensure
    Legion::Settings[:extensions][:knowledge] = previous
  end

  config.example_status_persistence_file_path = '.rspec_status'
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.order = :random
  Kernel.srand config.seed
end
