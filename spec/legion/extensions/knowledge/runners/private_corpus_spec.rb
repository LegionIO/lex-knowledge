# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Private Knowledge operations with the installed Data models' do
  include_context 'an identified Knowledge process'

  let(:directory) { Dir.mktmpdir }
  let(:path) { File.join(directory, 'notes.md') }
  let(:maintenance) { Legion::Extensions::Knowledge::Runners::Maintenance }
  let(:resolver) { Legion::Extensions::Knowledge::Helpers::CorpusIdentity }
  let(:request_class) do
    klass = Struct.new(:kind, :source, :key) do
      def to_caller_hash(**)
        { requested_by: { type: kind, principal_id: key } }
      end
    end
    stub_const('Legion::Identity::Request', klass)
  end

  # The installed named models bind to a connection at load time. Keep that
  # fixture alive for the identity and corpus contracts that use it.
  before(:context) do
    @previous_data = Legion::Settings[:data].dup
    @database_directory = Dir.mktmpdir
    options = { adapter: 'sqlite', creds: { database: File.join(@database_directory, 'corpus.db') } }
    Legion::Settings[:data].merge!(Legion::Data::Settings.default.merge(options))
    Legion::Data.setup_global
  end

  after(:context) do
    Legion::Data.shutdown
    Legion::Settings[:data].replace(@previous_data)
    FileUtils.remove_entry(@database_directory) if @database_directory
  end

  after { FileUtils.remove_entry(directory) }

  it 'leaves signed requests unmapped while Data is offline' do
    allow(Legion::Data).to receive(:connected?).and_return(false)
    expect(Legion::Data::Models).not_to receive(:loaded_models)
    expect(Legion::Data::Model::Identity::Provider).not_to receive(:where)

    expect(resolver.for_request(request_identity: request_class.new(:human, :jwt, "human:#{'3' * 64}").freeze)).to be_nil
  end

  it 'requires the provider, identity and principal models before consulting any binding' do
    request = request_class.new(:human, :jwt, "human:#{'4' * 64}").freeze
    loaded = Legion::Data::Models.loaded_models
    expect(Legion::Data::Model::Identity::Provider).not_to receive(:where)
    partial = %w[identity/providers identity/identity identity/principal].map { |name| loaded - [name] }
    [nil, *partial].each do |available|
      allow(Legion::Data::Models).to receive(:loaded_models).and_return(available)
      expect(resolver.for_request(request_identity: request)).to be_nil
    end
  end

  it 'refuses retrieval when a loaded model belongs to a previous connection' do
    request = request_class.new(:human, :jwt, "human:#{'5' * 64}").freeze
    allow(Legion::Data::Model::Identity::Principal).to receive(:db).and_return(Object.new)
    expect(Legion::Data::Model::Identity::Provider).not_to receive(:where)
    stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new)
    expect(Legion::Extensions::Apollo::Runners::Knowledge).not_to receive(:retrieve_relevant)

    query = Legion::Extensions::Knowledge::Runners::Query
    expect(query.retrieve(question: 'notes', request_identity: request)).to include(success: false, error: 'identity_required', sources: [])
    expect(query.query(question: 'notes', request_identity: request, synthesize: false)).to include(success: false, error: 'identity_required', sources: [])
  end

  it 'requires one active, provider-scoped login binding to a human principal for signed lookup' do
    provider = Legion::Data::Model::Identity::Provider.create(name: 'jwt', provider_type: 'authenticate', facing: 'human')
    first = Legion::Data::Model::Identity::Principal.create(canonical_name: 'first', kind: 'human')
    other = Legion::Data::Model::Identity::Principal.create(canonical_name: 'second', kind: 'human')
    key = "human:#{'1' * 64}"
    mapping = { provider_id: provider.id, provider_identity_key: key, active: true }
    active = Legion::Data::Model::Identity::Identity.create(**mapping, principal_id: first.id)
    request = request_class.new(:human, :jwt, key).freeze
    expect(resolver.for_request(request_identity: request)).to eq(first.id)
    expect(resolver.for_request(request_identity: request_class.new(:human, :jwt, "human:#{'2' * 64}").freeze)).to be_nil
    collision = Legion::Data::Model::Identity::Identity.create(**mapping, principal_id: other.id)
    expect(resolver.for_request(request_identity: request)).to be_nil
    collision.update(active: false)
    active.update(active: false)
    expect(resolver.for_request(request_identity: request)).to be_nil
    active.update(active: true)
    first.update(active: false)
    expect(resolver.for_request(request_identity: request)).to be_nil
    first.update(active: true)
    provider.update(enabled: false)
    expect(resolver.for_request(request_identity: request)).to be_nil
  end

  def document(index:, text:, owner: 41, file: path, scope: 'private', status: 'confirmed', source: {}, **attrs)
    context = { source_file: file, heading: 'Notes', chunk_index: index }.merge(source)
    Legion::Data::Model::Apollo::Entry.create(
      content: text, content_type: 'observation', source_agent: 'lex-knowledge', source_channel: 'corpus_ingest',
      source_context: Legion::JSON.dump(context), identity_principal_id: owner, access_scope: scope, status: status,
      **attrs
    )
  end

  it 'restores authorized citation coordinates and limits legacy neighbors to one section and revision' do
    process_identity[:db_principal_id] = 80
    source = { section_path: %w[Release Notes], revision: '1' * 64 }
    hit = document(index: 1, text: 'hit', owner: 80, source: source)
    document(index: 2, text: 'accepted', owner: 80, source: source)
    document(index: 2, text: 'same heading elsewhere', owner: 80, source: source.merge(section_path: %w[Draft Notes]))
    document(index: 2, text: 'other revision', owner: 80, source: source.merge(revision: '2' * 64))
    document(index: 2, text: 'not latest', owner: 80, source: source, is_latest: false)
    document(index: 2, text: 'expired', owner: 80, source: source, expires_at: Time.now - 60)
    peer = document(index: 2, text: 'foreign', owner: 81, source: source)
    stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new)
    hits = [hit, peer].map { |entry| entry.values.slice(:id, :content, :source_agent) }
    expect(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:retrieve_relevant)
      .with(hash_including(requesting_principal_id: 80, tags: %w[document_chunk documentchunk], tag_match: :any)).twice
      .and_return(success: true, entries: hits)
    query = Legion::Extensions::Knowledge::Runners::Query
    citations = query.retrieve(question: 'notes')[:sources]
    expect(citations).to contain_exactly(include(id: hit.id, source_file: path, heading: 'Notes', revision: source[:revision]))
    expanded = query.retrieve(question: 'notes', expand_neighbors: true)
    expect(expanded[:sources].map { |row| row[:content] }).to eq(%w[hit accepted])
  end

  context 'with two monitored roots and receipt-backed documents' do
    include_context 'a corpus writer'

    let(:ingest) { Legion::Extensions::Knowledge::Runners::Ingest }
    let(:query) { Legion::Extensions::Knowledge::Runners::Query }
    let(:store) { Legion::Extensions::Knowledge::Helpers::ManifestStore }
    let(:writer) { Legion::Extensions::Apollo::Runners::Knowledge }
    let(:entries) { Legion::Data::Model::Apollo::Entry }
    let(:first) { File.join(directory, 'first') }
    let(:second) { File.join(directory, 'second') }
    let(:file_a) { File.join(first, 'alpha.md') }
    let(:file_b) { File.join(second, 'beta.md') }
    let(:pending) { [] }

    before do
      process_identity[:db_principal_id] = 82
      Dir.mkdir(first)
      Dir.mkdir(second)
      Legion::Settings[:extensions][:knowledge][:monitors] = [first, second]
      allow(writer).to receive(:handle_ingest) do |**payload|
        writes << payload
        next({ success: true, mode: :async }) if pending.include?(payload[:content])

        row = payload.slice(:content, :content_type, :content_hash, :source_agent, :source_channel, :identity_principal_id, :access_scope)
        entry = entries.create(**row, status: 'confirmed', source_context: Legion::JSON.dump(payload[:context]))
        { success: true, entry_id: entry.id }
      end
      allow(writer).to receive(:retrieve_relevant) do |requesting_principal_id:, **|
        results = entries.where(identity_principal_id: requesting_principal_id).order(:id)
                         .map { |entry| entry.values.slice(:id, :content, :source_agent) }
        { success: true, entries: results }
      end
    end

    it 'keeps the last acknowledged revision readable and reuses previously stored chunks on retry' do
      File.write(file_a, "# Notes\nCommon\n# Terms\nOriginal")
      File.write(file_b, "# Notes\nCommon")
      expect(ingest.ingest_corpus).to include(success: true, chunks_created: 2, chunks_skipped: 1)
      original = store.load(corpus_path: first, strict: true)
      expect(original.first).to include(expected: 2, filtered: 0)
      expect(original.first[:occurrences].size).to eq(2)
      expect(original.first[:occurrences].map { |r| r[:section_index] }).to eq([0, 1])
      expect(original.first[:occurrences].inspect).not_to include('Original')
      sources = query.retrieve(question: 'notes')[:sources]
      expect(sources.find { |row| row[:content] == 'Common' }[:citations].size).to eq(2)

      File.write(file_a, "# Notes\nStaged\n# Terms\nReplacement")
      pending << 'Replacement'
      expect(ingest.ingest_corpus(path: first)).to include(success: false, error: :write_failed)
      expect(store.load(corpus_path: first)).to eq(original)
      expect(query.retrieve(question: 'notes')[:sources]).to eq(sources)

      pending.clear
      expect(ingest.ingest_corpus(path: first)).to include(success: true, chunks_created: 1, chunks_skipped: 1)
      expect(writes.count { |payload| payload[:content] == 'Staged' }).to eq(1)
      active = query.retrieve(question: 'notes')[:sources]
      expect(active.map { |row| row[:content] }).to contain_exactly('Common', 'Staged', 'Replacement')
      expect(active.find { |row| row[:content] == 'Common' }[:source_file]).to eq(file_b)

      File.unlink(file_a)
      expect(ingest.ingest_corpus(path: first)).to include(success: true, files_removed: 1)
      expect(maintenance.cleanup_orphans(path: first, dry_run: false)).to include(success: true, archived: 3)
      expect(query.retrieve(question: 'notes')[:sources]).to contain_exactly(include(content: 'Common', source_file: file_b))
    end
  end

  it 'limits neighbors, duplicates, access counts and archival to live private entries of this owner' do
    first = document(index: 0, text: 'before', access_count: 3, content_hash: 'first')
    hit = document(index: 1, text: 'hit', confidence: 0.2, embedding: '[1]', created_at: Time.now - (8 * 86_400))
    document(index: 2, text: 'after')
    document(index: 2, text: 'archived', status: 'archived', content_hash: 'archived')
    other = document(index: 0, text: 'other owner', owner: 99, content_hash: 'other')
    shared = document(index: 2, text: 'global', scope: 'global', content_hash: 'global')
    sibling = document(index: 2, text: 'sibling folder', file: "#{directory}-elsewhere/notes.md")
    notice = document(index: nil, text: 'retirement notice')
    [first, other, shared, notice].each do |entry|
      Legion::Data::Model::Apollo::AccessLog.create(entry_id: entry.id, action: 'query', agent_id: 'fixture')
    end
    Legion::Data::Model::Apollo::AccessLog.create(entry_id: first.id, action: 'ingest', agent_id: 'fixture')

    stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new)
    allow(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:retrieve_relevant)
      .and_return(success: true, entries: [{ id: hit.id, content: 'hit', distance: 0.1 }])
    result = Legion::Extensions::Knowledge::Runners::Query.retrieve(question: 'notes', expand_neighbors: true)
    expect(result[:sources].map { |source| source[:content] }).to eq(%w[before hit after])
    expect(result[:sources][1]).to include(source_file: path, chunk_index: 1, distance: 0.1)

    chunks = %w[first archived other global].map { |value| { content_hash: value } }
    pending = Legion::Extensions::Knowledge::Runners::Ingest.send(:missing_chunks, chunks: chunks, principal_id: 41)
    expect(pending).to eq(chunks.drop(1))

    health = maintenance.health(path: directory)
    expect(health[:apollo]).to include(total_chunks: 3, by_status: { confirmed: 3 }, stale_count: 1, never_accessed: 2,
                                       unique_source_files: 1, embedding_coverage: 0.3333)
    expect(maintenance.detect_orphans(path: directory)).to include(orphan_files: [path], total_apollo_chunks: 3)
    report = maintenance.quality_report
    expect(report[:summary]).to include(total_queries: 1, chunks_never_accessed: 3, chunks_below_threshold: 1)
    expect(report[:hot_chunks]).to contain_exactly(include(id: first.id, source_file: path))
    expect(report[:cold_chunks]).to contain_exactly(include(id: hit.id, source_file: path))
    expect(report[:low_confidence]).to contain_exactly(include(id: hit.id, confidence: 0.2))

    expect(maintenance.cleanup_orphans(path: directory, dry_run: false)).to include(success: false)
    manifest = Legion::Extensions::Knowledge::Helpers::ManifestStore.store_path(corpus_path: directory)
    File.write(manifest, 'corrupt')
    expect(maintenance.cleanup_orphans(path: directory, dry_run: false)).to include(success: false)
    expect(first.refresh[:status]).to eq('confirmed')
    expect(Legion::Extensions::Knowledge::Helpers::ManifestStore.save(corpus_path: directory, manifest: [])).to be(true)
    expect(maintenance.cleanup_orphans(path: directory, dry_run: false)).to include(success: true, archived: 3)
    expect(first.refresh[:status]).to eq('archived')
    [other, shared, sibling, notice].each { |row| expect(row.refresh[:status]).to eq('confirmed') }
    expect(maintenance.quality_report[:summary][:total_queries]).to eq(0)
    process_identity[:db_principal_id] = nil
    expect(maintenance.quality_report[:summary]).to include(total_queries: 0, chunks_never_accessed: 0)
  end
end
