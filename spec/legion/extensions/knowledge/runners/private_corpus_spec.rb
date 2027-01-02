# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Private Knowledge operations with the installed Data models' do
  include_context 'an identified Knowledge process'

  let(:directory) { Dir.mktmpdir }
  let(:path) { File.join(directory, 'notes.md') }
  let(:maintenance) { Legion::Extensions::Knowledge::Runners::Maintenance }
  let(:resolver) { Legion::Extensions::Knowledge::Helpers::CorpusIdentity }
  let(:request_class) do
    klass = Struct.new(:kind, :source, :key, :canonical_name) do
      def to_caller_hash(**)
        { requested_by: { type: kind, principal_id: key } }
      end
    end
    stub_const('Legion::Identity::Request', klass)
    stub_const('Legion::Identity::Request::SOURCE_NORMALIZATION', { local: :system }.freeze)
    klass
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

  context 'when the host supplies a request identity' do
    include_context 'a corpus writer'

    let(:ingest) { Legion::Extensions::Knowledge::Runners::Ingest }
    let(:monitor) { Legion::Extensions::Knowledge::Runners::Monitor }
    let(:corpus) { Legion::Extensions::Knowledge::Runners::Corpus }
    let(:local) { request_class.new(:human, :system, 'system:reader', 'reader').freeze }
    let(:denied) { { success: false, error: 'identity_required' } }

    before do
      allow(Legion::Identity::Process).to receive(:kind).and_return(:human)
      allow(Legion::Identity::Process).to receive(:source).and_return(:local)
      process_identity[:db_principal_id] = 92
    end

    it 'uses the signed caller for inline ownership, duplicate checks and quality reports without granting access to local sources' do
      provider = Legion::Data::Model::Identity::Provider.create(name: 'kerberos', provider_type: 'authenticate', facing: 'human')
      person = Legion::Data::Model::Identity::Principal.create(canonical_name: 'writer', kind: 'human')
      key = "human:#{'7' * 64}"
      login = Legion::Data::Model::Identity::Identity.create(provider_id: provider.id, provider_identity_key: key, active: true, principal_id: person.id)
      request = request_class.new(:human, :kerberos, key, 'reader').freeze
      claims = { access_scope: 'global', identity_principal_id: 92, identity_id: 73, identity_canonical_name: 'reader' }
      input = { content: 'New planting guide', request_identity: request, metadata: claims.merge(tags: ['planting']), **claims }

      expect(ingest.ingest_content(**input)).to include(success: true, chunks: 1)
      payload = writes.fetch(0)
      expect(payload).to include(access_scope: 'private', identity_principal_id: person.id, identity_id: nil, identity_canonical_name: nil)
      expect(payload[:context]).to include(source_origin: 'inline', labels: ['planting'])
      expect(payload[:context]).not_to include(:identity_principal_id, :identity_id, :identity_canonical_name)
      document(index: 0, text: 'Host row', owner: 92, access_count: 2, content_hash: payload.fetch(:content_hash))
      expect(resolver.process_owner?(request_identity: request)).to be(false)
      expect(ingest.ingest_file(file_path: path, request_identity: request, **claims)).to eq(denied)
      expect(monitor.list_monitors(request_identity: request)).to eq(denied)

      process_identity[:db_principal_id] = nil
      expect(ingest.ingest_content(**input)).to include(success: true, chunks: 1)
      mine = document(index: 0, text: input[:content], owner: person.id, access_count: 3, content_hash: payload.fetch(:content_hash))
      expect(ingest.ingest_content(**input)).to include(success: true, chunks: 0)
      expect(maintenance.quality_report(request_identity: request)[:hot_chunks]).to contain_exactly(include(id: mine.id))

      process_identity[:db_principal_id] = person.id
      expect(resolver.process_owner?(request_identity: request)).to be(true)
      login.update(active: false)
      expect(ingest.ingest_content(**input)).to include(denied)
      expect(resolver.process_owner?(request_identity: request)).to be(false)
      expect(writes.size).to eq(2)
    end

    it 'rejects absent, unverified and unbound callers before embedding or reading a local source, including previews' do
      expect(Legion::Extensions::Knowledge::Helpers::Manifest).not_to receive(:scan)
      expect(Legion::Extensions::Knowledge::Helpers::Manifest).not_to receive(:root_key)
      expect(Legion::Extensions::Knowledge::Helpers::ManifestStore).not_to receive(:load)
      expect(Legion::Extensions::Knowledge::Helpers::Parser).not_to receive(:parse)
      expect(ingest).not_to receive(:llm_embed_batch)
      expect(Legion::Extensions::Apollo::Runners::Knowledge).not_to receive(:handle_ingest)
      allow(Legion::Data).to receive(:connected?).and_return(false)
      invalid = [nil, local.to_h, local.dup, :process, request_class.new(:worker, :system, 'system:reader', 'reader').freeze,
                 request_class.new(:human, :system, 'system:other', 'reader').freeze, request_class.new(:human, :jwt, "human:#{'8' * 64}").freeze]
      invalid.each do |identity|
        scope = { request_identity: identity, identity_principal_id: 92, access_scope: 'global' }
        expect(ingest.ingest_content(content: 'test', **scope)).to eq(denied.merge(status: :failed))
        expect(ingest.ingest_file(file_path: path, **scope)).to eq(denied)
        expect(ingest.ingest_corpus(path: directory, dry_run: true, **scope)).to eq(denied)
        expect(ingest.ingest_corpus(monitors: [directory], scheduled: true, **scope)).to eq(denied)
        expect(ingest.scan_corpus(path: directory, **scope)).to eq(denied)
        expect(maintenance.health(path: directory, **scope)).to eq(denied)
        expect(maintenance.detect_orphans(path: directory, **scope)).to eq(denied)
        expect(maintenance.cleanup_orphans(path: directory, dry_run: false, **scope)).to eq(denied)
        expect(maintenance.reindex(path: directory, **scope)).to eq(denied)
        expect(maintenance.quality_report(**scope)).to eq(denied)
        expect(corpus.corpus_stats(path: directory, **scope)).to eq(denied)
        expect(corpus.manifest_path(path: directory, **scope)).to be_nil
      end
      process_identity[:db_principal_id] = nil
      expect(resolver.process_owner?(request_identity: local)).to be(false)
      expect(ingest.ingest_content(content: 'test', request_identity: local)).to include(denied)
      expect(ingest.ingest_corpus(path: directory, request_identity: local)).to eq(denied)
    end

    it 'keeps monitor configuration private and unchanged on rejected requests' do
      settings = Legion::Settings[:extensions][:knowledge]
      settings[:monitors] = [directory]
      expect(Legion::Extensions::Knowledge::Helpers::Manifest).not_to receive(:scan)
      expect(File).not_to receive(:directory?).with(path)
      expect(monitor.add_monitor(path: path, request_identity: nil)).to eq(denied)
      expect(monitor.remove_monitor(identifier: directory, request_identity: nil)).to eq(denied)
      expect(monitor.list_monitors(request_identity: nil)).to eq(denied)
      expect(monitor.monitor_status(request_identity: nil)).to eq(denied)
      expect(monitor.resolve_monitors(request_identity: nil)).to be_empty
      expect(settings[:monitors]).to eq([directory])
    end

    it 'keeps an empty watcher idle and skips caller lookups for disabled ingestion' do
      expect(resolver).not_to receive(:current)
      expect(resolver).not_to receive(:for_request)
      expect(ingest.ingest_corpus(scheduled: true)).to include(success: true, monitors_processed: 0)
      Legion::Settings[:extensions][:knowledge][:enabled] = false
      expect(ingest.ingest_corpus(path: directory, request_identity: local)).to include(error: :disabled)
      expect(ingest.ingest_content(content: 'test', request_identity: local)).to include(error: :disabled)
    end

    it 'keeps the bound local owner for files, scheduled scans and manifests regardless of request fields' do
      File.write(path, 'Local guide')
      scope = { request_identity: local, access_scope: 'global', identity_principal_id: 50, owner: { identity_principal_id: 50 } }
      expect(resolver.process_owner?(request_identity: local)).to be(true)
      expect(monitor.add_monitor(path: directory, **scope)).to include(success: true)
      expect(monitor.list_monitors(**scope)[:monitors]).to contain_exactly(include(path: directory))
      expect(monitor.monitor_status(**scope)).to include(total_monitors: 1, total_files: 1)
      expect(ingest.scan_corpus(path: directory, **scope)).to include(success: true, file_count: 1)
      expect(ingest.ingest_file(file_path: path, **scope)).to include(success: true, chunks_created: 1)
      expect(ingest.ingest_corpus(path: directory, **scope)).to include(success: true, files_added: 0)
      expect(ingest.ingest_corpus(scheduled: true)).to include(success: true, files_added: 0, monitors_processed: 1)
      expect(maintenance.health(path: directory, **scope)[:local]).to include(manifest_exists: true)
      expect(maintenance.cleanup_orphans(path: directory, **scope)).to include(success: true, archived: 0)
      expect(monitor.remove_monitor(identifier: directory, **scope)).to include(success: true)
      expect(writes.size).to eq(1)
      expect(writes).to all(include(access_scope: 'private', identity_principal_id: 92, identity_id: 73, identity_canonical_name: 'reader'))
    end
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
    let(:legacy) { false }

    before do
      process_identity[:db_principal_id] = 82
      Dir.mkdir(first)
      Dir.mkdir(second)
      Legion::Settings[:extensions][:knowledge][:monitors] = [first, second]
      allow(writer).to receive(:handle_ingest) do |**payload|
        writes << payload
        next({ success: true, mode: :async }) if pending.include?(payload[:content])

        row = payload.slice(:content, :content_type, :content_hash, :source_agent, :source_channel, :identity_principal_id, :access_scope)
        entry = entries.create(**row, status: 'confirmed', is_latest: legacy || payload.fetch(:is_latest, true),
                                      source_context: Legion::JSON.dump(payload[:context]))
        { success: true, entry_id: entry.id }
      end
      allow(writer).to receive(:retrieve_relevant) do |requesting_principal_id:, limit:, entry_ids: nil, **|
        rows = entries.where(identity_principal_id: requesting_principal_id).exclude(status: 'archived').order(:id)
        rows = rows.where(is_latest: true) unless legacy
        rows = rows.where(id: entry_ids) if entry_ids && !legacy
        results = rows.limit(limit).map { |entry| entry.values.slice(:id, :content, :source_agent) }
        { success: true, entries: results }
      end
    end

    it 'returns the replacement at top one while retaining evidence and repairing an interrupted visibility change' do
      process_identity[:db_principal_id] = 83
      Legion::Settings[:extensions][:knowledge][:monitors] = [first]
      File.write(file_a, "# Notes\nCopper nozzle")
      expect(ingest.ingest_corpus).to include(success: true)
      old = query.retrieve(question: 'nozzle', top_k: 1)[:sources].first
      original = entries[old[:id]].values
      File.write(file_a, "# Notes\nSilver nozzle")
      expect(ingest.ingest_corpus(path: first)).to include(success: true, files_changed: 1)
      current = query.retrieve(question: 'nozzle', top_k: 1)[:sources]
      expect(current).to contain_exactly(include(content: 'Silver nozzle', source_label: 'alpha.md', document_id: old[:document_id]))
      expect(current.first[:revision]).not_to eq(old[:revision])
      expect(entries[old[:id]].values).to eq(original.merge(is_latest: false))

      entries.where(id: old[:id]).update(is_latest: true)
      entries.where(id: current.first[:id]).update(is_latest: false)
      expect(ingest).not_to receive(:llm_embed_batch)
      expect(ingest.ingest_corpus(path: first)).to include(success: true, files_changed: 0)
      expect(query.retrieve(question: 'nozzle', top_k: 1)[:sources]).to eq(current)
      File.write(file_a, "# Notes\nCopper nozzle")
      expect(ingest.ingest_file(file_path: file_a)).to include(success: true, chunks_skipped: 1)
      expect(query.retrieve(question: 'nozzle', top_k: 1)[:sources]).to eq([old])
    end

    it 'keeps each expanded receipt neighbor tied to its original issuer and lineage' do
      process_identity[:db_principal_id] = 96
      File.write(file_a, "# Notes\nFirst passage\n\nSecond passage")
      Legion::Settings[:extensions][:knowledge][:chunker][:max_tokens] = 4
      Legion::Settings[:extensions][:knowledge][:chunker][:overlap_tokens] = 0
      expect(ingest.ingest_file(file_path: file_a)).to include(success: true, chunks_created: 2)
      current = entries.where(identity_principal_id: 96).order(:id).all
      current.each_with_index do |row, index|
        context = Legion::JSON.load(row.source_context).merge(family: "family-#{index}", source_entry_ids: [100 + index])
        row.update(source_context: Legion::JSON.dump(context), source_provider: "provider-#{index}", source_channel: 'corpus_ingest')
      end
      expect(writer).to receive(:retrieve_relevant).with(hash_including(requesting_principal_id: 96, limit: 1))
                                                   .and_return(success: true, entries: [current.first.values])

      result = query.retrieve(question: 'passage', top_k: 1, expand_neighbors: true, neighbor_radius: 1)
      expect(result.fetch(:sources)).to contain_exactly(
        include(id: current[0].id, source_agent: 'lex-knowledge', source_provider: 'provider-0', source_channel: 'corpus_ingest',
                content_hash: current[0].content_hash.rstrip, family: 'family-0', source_entry_ids: [100]),
        include(id: current[1].id, source_agent: 'lex-knowledge', source_provider: 'provider-1', source_channel: 'corpus_ingest',
                content_hash: current[1].content_hash.rstrip, family: 'family-1', source_entry_ids: [101])
      )
    end

    it 'retains the prior receipt if a database update fails and retries without re-embedding' do
      process_identity[:db_principal_id] = 84
      Legion::Settings[:extensions][:knowledge][:monitors] = [first]
      File.write(file_a, "# Notes\nFirst publication")
      expect(ingest.ingest_file(file_path: file_a)).to include(success: true)
      old = store.load(corpus_path: first, strict: true)
      File.write(file_a, "# Notes\nSecond publication")
      versions = Legion::Extensions::Knowledge::Helpers::CorpusVersions
      publication = versions.new(root: first, owner: resolver.current)
      allow(versions).to receive(:new).and_return(publication)
      allow(publication).to receive(:mark).and_wrap_original do |original, **options|
        raise Sequel::DatabaseError, 'fixture interrupted' unless options[:latest]

        original.call(**options)
      end
      expect(ingest.ingest_file(file_path: file_a)).to include(success: false, error: :manifest_write_failed)
      expect(store.load(corpus_path: first, strict: true)).to eq(old)
      expect(query.retrieve(question: 'publication')[:sources]).to contain_exactly(include(content: 'First publication'))

      allow(publication).to receive(:mark).and_call_original
      expect(ingest).not_to receive(:llm_embed_batch)
      expect(ingest.ingest_file(file_path: file_a)).to include(success: true, chunks_skipped: 1)
      expect(query.retrieve(question: 'publication')[:sources]).to contain_exactly(include(content: 'Second publication'))
    end

    it 'uses the receipt IDs for new and unchanged files without searching historical source paths' do
      process_identity[:db_principal_id] = 93
      Legion::Settings[:extensions][:knowledge][:monitors] = [first]
      queries = []
      logger = spy('database queries')
      allow(logger).to receive(:info) { |statement| queries << statement if statement.include?('SELECT') }
      entries.db.loggers << logger
      expect(Legion::Extensions::Knowledge::Helpers::CorpusReceipts).not_to receive(:new)
      File.write(file_a, 'First new file')
      expect(ingest.ingest_corpus(path: first)).to include(success: true, files_added: 1)
      File.write(File.join(first, 'other.md'), 'Second new file')
      expect(ingest.ingest_corpus(path: first)).to include(success: true, files_added: 1)
      expect(ingest.ingest_corpus(path: first)).to include(success: true, files_added: 0)
      expect(queries).not_to be_empty
      expect(queries.join).not_to include('source_file')
    ensure
      entries.db.loggers.delete(logger)
    end

    it 'keeps the previous successful revision when the monitor stops after the last write' do
      process_identity[:db_principal_id] = 87
      settings = Legion::Settings[:extensions][:knowledge]
      settings[:monitors] = [first]
      File.write(file_a, "# Notes\nStill current")
      expect(ingest.ingest_corpus(scheduled: true)).to include(success: true)
      prior = store.load(corpus_path: first, strict: true)
      File.write(file_a, "# Notes\nNot yet accepted")
      allow(writer).to receive(:handle_ingest) do |**payload|
        row = payload.slice(:content, :content_type, :content_hash, :source_agent, :source_channel, :identity_principal_id, :access_scope, :is_latest)
        staged = entries.create(**row, status: 'candidate', source_context: Legion::JSON.dump(payload[:context]))
        settings[:monitors] = []
        { success: true, entry_id: staged.id }
      end
      expect(ingest.ingest_corpus(scheduled: true)).to include(success: false, error: :stopping)
      expect(store.load(corpus_path: first, strict: true)).to eq(prior)
      expect(query.retrieve(question: 'notes')[:sources]).to contain_exactly(include(content: 'Still current'))
    end

    it 'refuses to hide the last known source when a replacement receipt points to an unrelated entry' do
      process_identity[:db_principal_id] = 88
      File.write(file_a, "# Notes\nVerified")
      expect(ingest.ingest_file(file_path: file_a)).to include(success: true)
      other = document(index: 0, owner: 98, text: 'Unrelated')
      File.write(file_a, "# Notes\nNew document")
      allow(writer).to receive(:handle_ingest).and_return(success: true, entry_id: other.id)
      expect(ingest.ingest_file(file_path: file_a)).to include(success: false, error: :manifest_write_failed)
      expect(other.refresh.is_latest).to be(true)
      expect(query.retrieve(question: 'notes')[:sources]).to contain_exactly(include(content: 'Verified'))
    end

    it 'resolves exact source labels before ranking and rechecks each citation against the authenticated owner' do
      process_identity[:db_principal_id] = 85
      allow(Legion::Identity::Process).to receive(:kind).and_return(:human)
      allow(Legion::Identity::Process).to receive(:source).and_return(:local)
      local = request_class.new(:human, :system, 'system:reader', 'reader').freeze
      File.write(file_a, "# Notes\nHigher ranked\n# Terms\nShared fact")
      File.write(file_b, "# Notes\nShared fact")
      expect(ingest.ingest_corpus).to include(success: true, chunks_skipped: 1)
      selection = { question: 'notes', source_labels: ['beta.md'], top_k: 1, request_identity: local }
      selected = query.retrieve(**selection)[:sources]
      expect(selected).to contain_exactly(include(content: 'Shared fact', source_label: 'beta.md', source_file: file_b))
      source = selected.first
      receipt = source.slice(:id, :source_label, :document_id, :revision).merge(digest: Digest::SHA256.hexdigest(source[:content]))
      verifier = Legion::Extensions::Knowledge::Helpers::CorpusReceipts
      expect(verifier.current_sources?(request_identity: local, sources: [receipt])).to be(true)
      expect(verifier.current_sources?(request_identity: nil, sources: [receipt])).to be(false)
      expect(verifier.current_sources?(sources: [receipt])).to be(false)
      expect(verifier.current_sources?(request_identity: local, sources: [])).to be(false)
      expect(verifier.current_sources?(request_identity: local, sources: [receipt] * 9)).to be(false)
      %i[digest document_id revision source_label].each do |key|
        expect(verifier.current_sources?(request_identity: local, sources: [receipt, receipt.merge(key => '9' * 64)])).to be(false)
      end
      expect(query.retrieve(**selection, source_labels: ['BETA.md'])[:sources]).to be_empty
      expect(query.retrieve(**selection, source_labels: [file_b])[:sources]).to be_empty
      File.write(file_b, "# Notes\nShared fact\n# Terms\nRevised")
      expect(ingest.ingest_corpus(path: second)).to include(success: true)
      expect(verifier.current_sources?(request_identity: local, sources: [receipt])).to be(false)
      expect(query.retrieve(**selection)[:sources].first[:id]).to eq(receipt[:id])
    end

    it 'does not broaden an invalid, oversized or unavailable filename lookup into other retrieval or synthesis' do
      process_identity[:db_principal_id] = 89
      File.write(file_a, "# Notes\nOne\n# Terms\nTwo")
      expect(ingest.ingest_file(file_path: file_a)).to include(success: true)
      expect(writer).not_to receive(:retrieve_relevant)
      expect(query).not_to receive(:synthesize_answer)
      Legion::Settings[:extensions][:knowledge][:query][:source_label_limit] = 1
      expect(query.query(question: 'notes', source_labels: %w[alpha.md beta.md])[:sources]).to be_empty
      [['../alpha.md'], ['a\\b.md'], ["note\nfile.md"], ['x' * 256], [], ['alpha.md'] * 9, ['missing.md']].each do |labels|
        expect(query.query(question: 'notes', source_labels: labels)[:sources]).to be_empty
      end
      Legion::Settings[:extensions][:knowledge][:query][:source_entry_limit] = 1
      expect(query.query(question: 'notes', source_labels: ['alpha.md'])[:sources]).to be_empty
      Legion::Settings[:extensions][:knowledge][:query][:source_entry_limit] = 0
      expect { query.retrieve(question: 'notes', source_labels: ['alpha.md']) }.to raise_error(ArgumentError, /source_entry_limit/)
    end

    context 'with exact document citations' do
      let(:receipts) { Legion::Extensions::Knowledge::Helpers::CorpusReceipts }
      let(:local) { request_class.new(:human, :system, 'system:reader', 'reader').freeze }
      let(:selection) { { question: 'notes', source_labels: ['alpha.md'], top_k: 1, request_identity: local } }

      before do
        allow(Legion::Identity::Process).to receive_messages(kind: :human, source: :local)
      end

      def receipt_for(source)
        source.slice(:id, :source_label, :document_id, :revision).merge(digest: Digest::SHA256.hexdigest(source.fetch(:content)))
      end

      it 'preserves differences in case and whitespace across files, sections and edits' do
        process_identity[:db_principal_id] = 94
        original = 'Turn valve ALPHA at dawn.'
        lower = 'Turn valve alpha at dawn.'
        spaced = 'Turn valve  alpha at dawn.'
        File.write(file_b, original)
        File.write(file_a, "# First\n#{lower}\n# Second\n#{spaced}")
        expect(ingest.ingest_file(file_path: file_b)).to include(success: true)
        expect(ingest.ingest_file(file_path: file_a)).to include(success: true, chunks_created: 2)
        current = query.retrieve(**selection, top_k: 2)[:sources]
        expect(current.map { |row| row[:content] }).to eq([lower, spaced])
        expect(current.map { |row| row[:id] }.uniq.size).to eq(2)

        cited = receipt_for(current.first)
        expect(receipts.current_sources?(sources: [cited], request_identity: local)).to be(true)
        File.write(file_a, spaced)
        expect(ingest.ingest_file(file_path: file_a)).to include(success: true, chunks_skipped: 1)
        expect(query.retrieve(**selection)[:sources]).to contain_exactly(include(content: spaced))
        expect(receipts.current_sources?(sources: [cited], request_identity: local)).to be(false)
      end

      it 'does not confirm modified stored text against its original exact receipt' do
        process_identity[:db_principal_id] = 95
        File.write(file_a, 'Use valve ALPHA at dawn.')
        expect(ingest.ingest_file(file_path: file_a)).to include(success: true)
        cited = receipt_for(query.retrieve(**selection)[:sources].first)
        replacement = 'Use valve alpha at dawn.'
        entries.where(id: cited[:id]).update(content: replacement)
        expect(query.retrieve(**selection)[:sources]).to be_empty
        changed = cited.merge(digest: Digest::SHA256.hexdigest(replacement))
        expect(receipts.current_sources?(sources: [changed], request_identity: local)).to be(false)
      end

      it 'rejects a second document with the same basename before ranking and on later checks of a saved citation' do
        process_identity[:db_principal_id] = 96
        File.write(file_a, (1..5).map { |n| "# Section #{n}\nWater bed #{n}" }.join("\n"))
        expect(ingest.ingest_file(file_path: file_a)).to include(success: true, chunks_created: 5)
        cited = receipt_for(query.retrieve(**selection)[:sources].first)
        expect(receipts.current_sources?(sources: [cited], request_identity: local)).to be(true)

        duplicate = File.join(second, 'alpha.md')
        File.write(duplicate, 'A different guide')
        expect(ingest.ingest_file(file_path: duplicate)).to include(success: true)
        expect(writer).not_to receive(:retrieve_relevant)
        expect(query).not_to receive(:synthesize_answer)
        [query.retrieve(**selection), query.query(**selection, top_k: nil)].each do |result|
          expect(result).to include(sources: [], metadata: include(retrieval_status: :failed, retrieval_error: :ambiguous_source_label))
        end
        expect(receipts.current_sources?(sources: [cited], request_identity: local)).to be(false)
      end

      it 'keeps two same-named files ambiguous even when they share one stored chunk' do
        process_identity[:db_principal_id] = 97
        duplicate = File.join(second, 'alpha.md')
        [file_a, duplicate].each { |path| File.write(path, 'Shared instructions') }
        expect(ingest.ingest_corpus).to include(success: true, chunks_created: 1, chunks_skipped: 1)
        expect(query.retrieve(**selection)[:metadata]).to include(retrieval_error: :ambiguous_source_label)
        expect(query.retrieve(question: 'notes')[:sources].first[:citations].size).to eq(2)
      end

      it 'can still discover both unmonitored roots when their only content is identical' do
        process_identity[:db_principal_id] = 101
        Legion::Settings[:extensions][:knowledge][:monitors] = []
        duplicate = File.join(second, 'alpha.md')
        [file_a, duplicate].each { |path| File.write(path, 'Manual instructions') }
        expect(ingest.ingest_corpus(path: first)).to include(success: true)
        expect(query.retrieve(**selection)[:sources]).to contain_exactly(include(content: 'Manual instructions'))
        expect(ingest.ingest_file(file_path: duplicate)).to include(success: true)
        expect(query.retrieve(**selection)[:metadata]).to include(retrieval_error: :ambiguous_source_label)
      end

      it 'rejects a second file published while Apollo was ranking the first' do
        process_identity[:db_principal_id] = 102
        File.write(file_a, 'Initial instructions')
        expect(ingest.ingest_file(file_path: file_a)).to include(success: true)
        allow(writer).to receive(:retrieve_relevant) do |entry_ids:, **|
          duplicate = File.join(second, 'alpha.md')
          File.write(duplicate, 'Additional instructions')
          expect(ingest.ingest_file(file_path: duplicate)).to include(success: true)
          { success: true, entries: [{ id: entry_ids.first, source_agent: 'lex-knowledge' }] }
        end
        expect(query).not_to receive(:synthesize_answer)
        expect(query.query(**selection)).to include(sources: [], metadata: include(retrieval_error: :ambiguous_source_label))
      end

      it 'retains an original legacy passage but withholds unverified aliases until a targeted import' do
        process_identity[:db_principal_id] = 103
        old = 'Use valve ALPHA at dawn.'
        revised = 'Use valve alpha at dawn.'
        legacy_key = Legion::Extensions::Knowledge::Helpers::Chunker.chunk(sections: [{ content: old }]).first.fetch(:content_hash)
        allow(receipts).to receive(:passage_key).and_return(legacy_key)
        File.write(file_a, old)
        File.write(file_b, revised)
        expect(ingest.ingest_corpus).to include(success: true, chunks_created: 1, chunks_skipped: 1)
        allow(receipts).to receive(:passage_key).and_call_original

        original = query.retrieve(**selection)[:sources].first
        expect(original).to include(content: old)
        expect(receipts.current_sources?(sources: [receipt_for(original)], request_identity: local)).to be(true)
        expect(query.retrieve(**selection, source_labels: ['beta.md'])[:sources]).to be_empty
        expect(ingest.ingest_file(file_path: file_b)).to include(success: true, chunks_created: 1)
        expect(query.retrieve(**selection, source_labels: ['beta.md'])[:sources]).to contain_exactly(include(content: revised))
        expect(query.retrieve(**selection)[:sources]).to eq([original])
      end

      it 'matches exact case and counts UTF-8 bytes in the requested filename' do
        process_identity[:db_principal_id] = 104
        label = "#{'水' * 84}.md"
        filename = File.join(first, label)
        File.write(filename, 'A seasonal schedule')
        expect(ingest.ingest_file(file_path: filename)).to include(success: true)
        expect(query.retrieve(**selection, source_labels: [label])[:sources]).to contain_exactly(include(source_label: label))
        expect(query.retrieve(**selection, source_labels: [label.upcase])[:sources]).to be_empty
        expect(receipts.labels?(values: ["a#{label}"])).to be(false)
      end
    end

    it 'checks every authenticated source and UTF-8 byte range before yielding any requested excerpts' do
      process_identity[:db_principal_id] = 91
      allow(Legion::Identity::Process).to receive(:kind).and_return(:human)
      allow(Legion::Identity::Process).to receive(:source).and_return(:local)
      local = request_class.new(:human, :system, 'system:reader', 'reader').freeze
      verifier = Legion::Extensions::Knowledge::Helpers::CorpusReceipts
      text = "Café opens at dawn. Grow 🌱 seedlings. #{'x' * 241}"
      File.write(file_a, "# Garden\n#{text}")
      expect(ingest.ingest_file(file_path: file_a)).to include(success: true)
      source = query.retrieve(question: 'garden', request_identity: local)[:sources].first
      receipt = source.slice(:id, :source_label, :document_id, :revision).merge(digest: Digest::SHA256.hexdigest(text))
      quotes = ['🌱 seedlings', 'opens at dawn']
      spans = quotes.map do |quote|
        { id: source[:id], offset: text.b.index(quote.b), length: quote.bytesize, digest: Digest::SHA256.hexdigest(quote) }
      end
      options = { sources: [receipt], request_identity: local }
      expect(writer).not_to receive(:retrieve_relevant)
      yielded = []
      expect(verifier.current_sources?(**options) { |values| yielded << values }).to be(true)
      expect(yielded).to be_empty
      expect(verifier.current_sources?(**options, spans: spans) { |values| yielded << values }).to be(true)
      expect(yielded).to eq([quotes])
      invalid = spans.first
      partial = text.byteslice(invalid[:offset], 1)
      long = 'x' * 241
      [{ id: 0 }, { offset: -1 }, { offset: text.bytesize }, { length: 0 }, { length: 2.0 }, { digest: '0' * 64 },
       { length: 1, digest: Digest::SHA256.hexdigest(partial) },
       { offset: text.b.index(long), length: long.bytesize, digest: Digest::SHA256.hexdigest(long) }].each do |bad|
        ranges = [spans.last, invalid.merge(bad)]
        expect(verifier.current_sources?(**options, spans: ranges) { |values| yielded << values }).to be(false)
      end
      expect(verifier.current_sources?(sources: [receipt], request_identity: nil, spans: spans) { |values| yielded << values }).to be(false)
      Legion::Settings[:extensions][:knowledge][:query][:source_label_limit] = 1
      expect(verifier.current_sources?(**options, spans: spans) { |values| yielded << values }).to be(false)
      expect(yielded).to eq([quotes])
    end

    context 'with an older Apollo service' do
      let(:legacy) { true }

      it 'fills top one after receipt filtering without making additional retrieval calls' do
        process_identity[:db_principal_id] = 86
        stub_const('Legion::Extensions::Apollo::VERSION', '0.4.55')
        Legion::Settings[:extensions][:knowledge][:monitors] = []
        %w[copper bronze silver].each do |metal|
          File.write(file_a, "# Notes\n#{metal} nozzle")
          expect(ingest.ingest_file(file_path: file_a)).to include(success: true)
        end
        expect(query.retrieve(question: 'nozzle', top_k: 1)[:sources]).to contain_exactly(include(content: 'silver nozzle'))
        expect(writer).to have_received(:retrieve_relevant).with(hash_including(limit: 3)).once
      end

      it 'allows for higher ranked writes that the old service could not stage' do
        process_identity[:db_principal_id] = 90
        stub_const('Legion::Extensions::Apollo::VERSION', '0.4.51')
        Legion::Settings[:extensions][:knowledge][:monitors] = []
        File.write(file_a, "# Notes\nLast complete")
        expect(ingest.ingest_file(file_path: file_a)).to include(success: true)
        File.write(file_a, "# Notes\nPartial\n# Terms\nPending")
        pending << 'Pending'
        expect(ingest.ingest_file(file_path: file_a)).to include(success: false)
        allow(writer).to receive(:retrieve_relevant) do |requesting_principal_id:, limit:, **|
          rows = entries.where(identity_principal_id: requesting_principal_id).reverse_order(:id).limit(limit)
          { success: true, entries: rows.map { |entry| entry.values.slice(:id, :content, :source_agent) } }
        end
        expect(query.retrieve(question: 'notes', top_k: 1)[:sources]).to contain_exactly(include(content: 'Last complete'))
        expect(writer).to have_received(:retrieve_relevant).with(hash_including(limit: 2)).once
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
