# frozen_string_literal: true

require 'spec_helper'

RSpec.shared_context 'local knowledge approvals' do
  let(:provider) { Legion::Extensions::Knowledge::Helpers::ApprovedSources }
  let(:store) { Legion::Extensions::Knowledge::Helpers::ApprovalFile.new }
  let(:config) { Legion::Settings[:extensions][:knowledge] }
  let(:owner) { Digest::SHA256.hexdigest('owner') }
  let(:scope) { Digest::SHA256.hexdigest('relationship generation and project') }
  let(:selector) { { agent_id: 'instance-one', scope: scope } }
  let(:topic) { 'Inspect rollback support before rollout.' }
  let(:path) { File.join(@directory, 'operations.md') }
  let(:row) { provider.approval(**selector, path: path, approved: true) }
  let(:root) { File.join(@directory, 'settings') }
  let(:private_directory) { File.join(root, '.knowledge-sources') }
  let(:state_path) { File.join(private_directory, 'approvals') }
  let(:selection) { selector.merge(path: path, purpose: :reference, owner: owner) }
  let(:revocation) { selection.merge(revision: row[:revision]) }

  # Corpus-only installations do not need Apollo. This is the typed provider
  # contract used by the unit tests, not an alternate production provider.
  let(:reference_class) do
    Class.new do
      attr_reader :id

      def self.approve(scope:, content:, sha256:, approved:, **)
        return unless approved && Digest::SHA256.hexdigest(content) == sha256

        new(scope: scope, text: content, id: Digest::SHA256.hexdigest([scope, sha256].join(':')))
      end

      def initialize(scope:, text:, id:, **)
        @scope = scope
        @text = text.dup.force_encoding(Encoding::UTF_8).freeze
        @id = id.freeze
        freeze
      end

      def read(scope:, **)
        @text if @scope == scope
      end
    end
  end

  around do |example|
    scratch = File.expand_path('tmp')
    FileUtils.mkdir_p(scratch)
    Dir.mktmpdir('approvals-', scratch) do |directory|
      @directory = File.realpath(directory)
      example.run
    end
  end

  before do
    stub_const('Legion::Apollo::Local::Reference', reference_class)
    allow(Legion::Settings::Loader).to receive(:default_directories).and_return([root])
    File.write(path, topic, perm: 0o600)
  end
end
