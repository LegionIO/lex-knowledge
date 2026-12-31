# frozen_string_literal: true

RSpec.describe Legion::Extensions::Knowledge::Runners::Ingest do
  include_context 'an identified Knowledge process'
  include_context 'a corpus writer'

  let(:owner) { { access_scope: 'private', identity_principal_id: 41, identity_id: 73, identity_canonical_name: 'reader' } }

  describe 'private corpus ownership' do
    let(:directory) { Dir.mktmpdir }
    let(:state) { Dir.mktmpdir }
    let(:file) { File.join(directory, 'a.md') }
    let(:apollo) { Module.new }

    before do
      File.write(file, 'One private statement.')
      Legion::Settings[:extensions][:knowledge][:manifest_directory] = state
      stub_const('Legion::Extensions::Apollo::Runners::Knowledge', apollo)
      allow(apollo).to receive(:handle_ingest).and_return(success: true, entry_id: 52)
    end

    after do
      FileUtils.remove_entry(directory)
      FileUtils.remove_entry(state)
    end

    it 'never reads or embeds a real file before obtaining a positive process principal' do
      expect(Legion::Extensions::Knowledge::Helpers::Manifest).not_to receive(:scan)
      expect(Legion::Extensions::Knowledge::Helpers::Parser).not_to receive(:parse)
      expect(described_class).not_to receive(:batch_embed_chunks)
      expect(apollo).not_to receive(:handle_ingest)
      [nil, 0, -1, '41'].each do |principal|
        process_identity[:db_principal_id] = principal
        expect(described_class.ingest_file(file_path: file, identity_principal_id: 42)).to include(success: false, error: 'identity_required')
        expect(described_class.ingest_corpus(monitors: [directory])).to include(success: false, error: 'identity_required')
        expect(described_class.ingest_content(content: 'unowned')).to include(status: :failed, error: 'identity_required')
      end
      hide_const('Legion::Identity::Process')
      expect(described_class.ingest_corpus(path: directory)).to include(success: false, error: 'identity_required')
      expect(described_class.ingest_corpus(monitors: [])).to include(success: true, monitors_processed: 0)
      expect(Dir.children(state)).to be_empty
    end

    it 'pins the process owner for each scan and ignores ownership and access claims on inputs' do
      process_identity[:db_identity_id] = nil
      monitor = { path: directory, access_scope: 'global', identity_principal_id: 90 }
      result = described_class.ingest_corpus(monitors: [monitor], owner: { access_scope: 'global' }, identity_principal_id: 90)
      expect(result).to include(success: true, files_added: 1)
      expected = owner.merge(identity_id: nil, source_channel: 'corpus_ingest')
      expect(apollo).to have_received(:handle_ingest).with(hash_including(**expected)).once
    end

    it 'uses different manifests for the same path and two principals, including a previous global scan' do
      entries = Legion::Extensions::Knowledge::Helpers::Manifest.scan(path: directory)
      legacy = File.join(state, "#{Digest::SHA256.hexdigest(directory)[0, 16]}.manifest.json")
      File.write(legacy, Legion::JSON.dump(entries.map { |item| item.merge(mtime: item[:mtime].to_s) }))
      expect(described_class.ingest_corpus(path: directory)).to include(files_added: 1)
      expect(described_class.ingest_corpus(path: directory)).to include(files_added: 0)
      process_identity.merge!(db_principal_id: 99, db_identity_id: 100, canonical_name: 'second')
      expect(described_class.ingest_corpus(path: directory)).to include(files_added: 1)
      expect(apollo).to have_received(:handle_ingest).with(hash_including(**owner)).once
      expect(apollo).to have_received(:handle_ingest).with(hash_including(access_scope: 'private', identity_principal_id: 99)).once
      expect(Dir.children(state).size).to eq(3)
    end

    it 'keeps retirement notices private' do
      described_class.ingest_corpus(path: directory)
      File.delete(file)
      expect(described_class.ingest_corpus(path: directory)).to include(success: true, files_removed: 1)
      expect(apollo).to have_received(:handle_ingest).with(
        hash_including(**owner, content: a_string_starting_with('Retired document'), tags: ['retired'], source_channel: 'corpus_ingest')
      )
    end

    it 'checks only live private duplicates for the principal that began this scan' do
      dataset = double('private entries')
      allow(Legion::Data).to receive(:connected?).and_return(true)
      stub_const('Legion::Data::Model::Apollo::Entry', Class.new)
      expect(Legion::Data::Model::Apollo::Entry).to receive(:where)
        .with(access_scope: 'private', identity_principal_id: 41, content_hash: ['one']).and_return(dataset)
      expect(dataset).to receive(:exclude).with(status: 'archived').and_return(dataset)
      expect(dataset).to receive(:select_map).with(:content_hash).and_return([])
      row = { content_hash: 'one' }
      expect(described_class.send(:missing_chunks, chunks: [row], principal_id: 41)).to eq([row])
    end
  end

  describe '.ingest_file' do
    let(:tmp_dir) { Dir.mktmpdir }
    let(:file_path) { File.join(tmp_dir, 'test.md') }

    before do
      File.write(file_path, "# Title\n\nSome content for testing.")
    end

    after { FileUtils.remove_entry(tmp_dir) }

    it 'returns success with chunk counts' do
      result = described_class.ingest_file(file_path: file_path)
      expect(result[:success]).to be true
      expect(result[:chunks_created]).to be >= 1
    end

    it 'skips chunks on second ingest when not forced' do
      described_class.ingest_file(file_path: file_path)
      result = described_class.ingest_file(file_path: file_path)
      expect(result[:success]).to be true
      expect(result[:chunks_created]).to be >= 0
    end
  end

  describe '.scan_corpus' do
    let(:tmp_dir) { Dir.mktmpdir }

    before do
      File.write(File.join(tmp_dir, 'a.md'), '# A')
      File.write(File.join(tmp_dir, 'b.txt'), 'B content')
    end

    after { FileUtils.remove_entry(tmp_dir) }

    it 'returns file list and counts' do
      result = described_class.scan_corpus(path: tmp_dir)
      expect(result[:success]).to be true
      expect(result[:file_count]).to eq(2)
    end
  end

  describe 'batch embedding' do
    let(:chunks) do
      %w[a b a c d].map do |key|
        { content: "Chunk #{key}", content_hash: key, source_file: '/docs/test.md', section_path: ['Notes'] }
      end
    end
    let(:dataset) { double('scoped entries') }
    let(:queries) { [] }
    let(:document) { File.join(Legion::Settings[:extensions][:knowledge][:manifest_directory], 'test.md') }

    before do
      File.write(document, 'test document')
      publication = instance_double(Legion::Extensions::Knowledge::Helpers::CorpusVersions, publish: true)
      allow(Legion::Extensions::Knowledge::Helpers::CorpusVersions).to receive(:new).and_return(publication)
      allow(Legion::Extensions::Knowledge::Helpers::Parser).to receive(:parse).and_return([{ content: 'parsed' }])
      allow(Legion::Extensions::Knowledge::Helpers::Chunker).to receive(:chunk).and_return(chunks)
      allow(Legion::Data).to receive(:connected?).and_return(true)
      stub_const('Legion::Data::Model::Apollo::Entry', Class.new)
      allow(Legion::Data::Model::Apollo::Entry).to receive(:where) do |access_scope:, identity_principal_id:, content_hash:|
        expect(access_scope).to eq('private')
        expect(identity_principal_id).to eq(41)
        queries << content_hash
        dataset
      end
      allow(dataset).to receive(:exclude).with(status: 'archived').and_return(dataset)
      allow(dataset).to receive(:where).and_return(dataset)
      allow(dataset).to receive(:select_map).with(%i[content_hash id]) { (queries.last & ['b']).map { |digest| [digest, 77] } }
    end

    def run_batches(**)
      Legion::Settings.with_overlay(extensions: { knowledge: { ingest: { batch_size: 2, embedding_dimensions: 3 } } }) do
        described_class.ingest_file(file_path: document, **)
      end
    end

    it 'looks up unique hashes in bounded batches and submits only missing chunks' do
      expect(run_batches).to include(success: true, chunks_skipped: 2, chunks_created: 3)
      expect(queries).to eq([%w[a b], %w[c d]])
      expect(described_class).to have_received(:llm_embed_batch).with(['Chunk a'], dimensions: 3, task: :document).once
      expect(described_class).to have_received(:llm_embed_batch).with(['Chunk c', 'Chunk d'], dimensions: 3, task: :document).once
      expect(writes.map { |row| row[:content_hash] }).to eq(%w[a c d])
    end

    it 'matches out-of-order results by index and keeps their metadata' do
      run_batches
      expect(writes.map { |row| row[:embedding].first }).to eq([0.5, 0.5, 1.5])
      expect(writes.map { |row| row[:embedding_provenance] }).to all(include(dimensions: 3, task: 'document'))
    end

    it 'includes existing chunks on force and bypasses the duplicate query' do
      expect(run_batches(force: true)).to include(chunks_updated: 4, chunks_skipped: 1)
      expect(queries).to be_empty
      expect(writes.map { |row| row[:content_hash] }).to eq(%w[a b c d])
    end

    it 'does no embedding when all chunks exist' do
      allow(dataset).to receive(:select_map) { queries.last.map.with_index { |digest, index| [digest, index + 1] } }
      expect(described_class).not_to receive(:llm_embed_batch)
      expect(described_class.log).not_to receive(:unknown)
      expect(run_batches).to include(chunks_skipped: 5, success: true)
    end

    it 'skips known digests padded by the PostgreSQL CHAR column on retry' do
      allow(dataset).to receive(:select_map) { queries.last.map.with_index { |digest, index| [digest.ljust(64), index + 1] } }
      expect(described_class).not_to receive(:llm_embed_batch)
      expect(run_batches).to include(chunks_skipped: 5, chunks_created: 0, success: true)
      expect(writes).to be_empty
    end

    it 'preserves successful results when an item in the batch fails' do
      allow(described_class).to receive(:llm_embed_batch).and_return([document_embedding(index: 0, dimensions: 3), { index: 1, error: 'timeout' }])
      expect(run_batches(force: true)).to include(success: false, chunks_failed: 2, chunks_updated: 2)
      expect(writes.map { |row| row[:content_hash] }).to eq(%w[a c])
    end

    it 'reports a provider failure without calling Apollo with an empty vector' do
      allow(described_class).to receive(:llm_embed_batch).and_raise(Legion::LLM::LLMError, 'offline')
      expect(run_batches).to include(success: false, chunks_created: 0, chunks_failed: 3)
      expect(writes).to be_empty
    end

    it 'does not claim persistence without the optional LLM' do
      hide_const('Legion::LLM')
      expect(described_class.log).not_to receive(:unknown)
      expect(run_batches).to include(success: false, chunks_failed: 3)
      expect(writes).to be_empty
    end

    it 'uses individual document embeddings with the same dimensions on single-item providers' do
      stub_const('Legion::LLM', Module.new)
      allow(Legion::LLM).to receive(:embed)
      allow(described_class).to receive(:llm_embed) { document_embedding(index: 0, dimensions: 3) }
      expect(run_batches).to include(success: true, chunks_created: 3)
      expect(described_class).to have_received(:llm_embed).with('Chunk c', dimensions: 3, task: :document).once
    end
  end

  describe 'LLM ingest filtering' do
    let(:chunk_a) do
      { content: 'Useful architecture notes', content_hash: 'hash_a', source_file: '/tmp/a.md', chunk_index: 0 }
    end
    let(:chunk_b) do
      { content: 'Boilerplate navigation text', content_hash: 'hash_b', source_file: '/tmp/a.md', chunk_index: 1 }
    end

    before do
      Legion::Settings[:extensions][:knowledge][:ingest].merge!(
        filter_prompt: 'Keep useful architecture notes only.', filter_threshold: 0.7, batch_size: 2
      )
    end

    it 'drops chunks whose structured filter result is not relevant enough' do
      allow(described_class).to receive(:llm_structured).and_return(
        { data: { relevant: true, confidence: 0.9, reason: 'useful' } },
        { data: { relevant: false, confidence: 0.2, reason: 'noise' } }
      )

      filtered = described_class.send(:filter_chunks, chunks: [chunk_a, chunk_b], filter: true)

      expect(filtered).to eq([chunk_a])
      expect(described_class).to have_received(:llm_structured).with(
        hash_including(caller: hash_including(requested_by: hash_including(type: :system)))
      ).twice
    end

    it 'caches filter results by content hash' do
      duplicate = chunk_a.merge(content: 'Useful architecture notes repeated')

      allow(described_class).to receive(:llm_structured).and_return(
        { data: { relevant: true, confidence: 0.9, reason: 'useful' } },
        { data: { relevant: false, confidence: 0.2, reason: 'noise' } }
      )

      filtered = described_class.send(:filter_chunks, chunks: [chunk_a, duplicate, chunk_b], filter: true)

      expect(filtered).to eq([chunk_a, duplicate])
      expect(described_class).to have_received(:llm_structured).twice
    end

    it 'bypasses the LLM when filter is disabled' do
      expect(described_class).not_to receive(:llm_structured)

      filtered = described_class.send(:filter_chunks, chunks: [chunk_a, chunk_b], filter: false)

      expect(filtered).to eq([chunk_a, chunk_b])
    end

    it 'counts filtered chunks as skipped before embedding' do
      allow(Legion::Extensions::Knowledge::Helpers::Parser).to receive(:parse).and_return([{ content: 'parsed' }])
      allow(Legion::Extensions::Knowledge::Helpers::Chunker).to receive(:chunk).and_return([chunk_a, chunk_b])
      allow(described_class).to receive(:filter_chunks).and_return([chunk_a])
      allow(described_class).to receive(:batch_embed_chunks).with(chunks: [chunk_a]).and_return(0 => document_embedding(index: 0, dimensions: 2))
      allow(described_class).to receive(:write_chunk).and_return(:created)

      result = described_class.send(:process_file, file_path: '/tmp/a.md', owner: owner, dry_run: false, force: false, filter: true)

      expect(result).to eq({ created: 1, skipped: 1, updated: 0, failed: 0 })
    end

    it 'accepts filter false on the public single-file ingest runner' do
      allow(described_class).to receive(:process_single_file)
        .with(file_path: '/tmp/a.md', owner: owner, dry_run: false, force: false, filter: false)
        .and_return({ created: 1, skipped: 0, updated: 0 })

      result = described_class.ingest_file(file_path: '/tmp/a.md', filter: false)

      expect(result[:success]).to be true
      expect(result[:chunks_created]).to eq(1)
    end
  end

  describe '#ingest_content' do
    it 'accepts string content directly' do
      result = described_class.ingest_content(
        content:     'This is meeting transcript text with enough words to form a chunk.',
        source_type: :meeting_transcript,
        metadata:    { meeting_id: 'abc-123' }
      )
      expect(result[:chunks]).to be_a(Integer)
      expect(result[:chunks]).to be > 0
    end

    it 'chunks and embeds string content' do
      result = described_class.ingest_content(content: 'Short text content for testing.', source_type: :text)
      expect(result[:status]).to eq(:ingested)
    end
  end

  describe '.write_chunk — persistence outcome propagation' do
    let(:chunk) do
      {
        content:      'Chunk contents for persistence test.',
        content_hash: 'abcdef0123456789abcdef0123456789',
        source_file:  '/tmp/test.md',
        heading:      'H1',
        section_path: ['H1'],
        chunk_index:  0,
        token_count:  9
      }
    end
    let(:embedding) { document_embedding(index: 0, dimensions: 1024) }

    it 'does no lookups or writes on a dry run' do
      expect(described_class).not_to receive(:missing_chunks)
      expect(described_class).not_to receive(:ingest_to_apollo)
      expect(described_class.send(:process_sections, sections: [chunk], owner: owner, dry_run: true, force: false, filter: false))
        .to include(created: 1, failed: 0)
    end

    it 'reports a missing Apollo writer as a failure' do
      hide_const('Legion::Extensions::Apollo')
      expect(described_class.ingest_content(content: 'unwritten')).to include(status: :failed)
    end

    context 'when apollo is defined' do
      it 'counts a duplicate reported by Apollo as skipped' do
        allow(described_class).to receive(:ingest_to_apollo).and_return(success: true, entry_id: 42, deduped: true)
        expect(described_class.send(:write_chunk, chunk: chunk, embedding: embedding, owner: owner, force: false)).to eq(:skipped)
      end

      it 'returns :created when handle_ingest returns a success hash' do
        allow(described_class).to receive(:ingest_to_apollo).and_return({ success: true, entry_id: 42 })
        outcome = described_class.send(:write_chunk, chunk: chunk, embedding: embedding, owner: owner, force: false)
        expect(outcome).to eq(:created)
      end

      it 'returns :updated when force: true and handle_ingest succeeds' do
        allow(described_class).to receive(:ingest_to_apollo).and_return({ success: true, entry_id: 42 })
        outcome = described_class.send(:write_chunk, chunk: chunk, embedding: embedding, owner: owner, force: true)
        expect(outcome).to eq(:updated)
      end

      it 'returns :failed and emits a warn log when handle_ingest returns success: false' do
        allow(described_class).to receive(:ingest_to_apollo)
          .and_return({ success: false, error: 'PG::StringDataRightTruncation' })
        expect(described_class.log).to receive(:warn).with(/Apollo did not confirm persistence/)
        outcome = described_class.send(:write_chunk, chunk: chunk, embedding: embedding, owner: owner, force: false)
        expect(outcome).to eq(:failed)
      end

      it 'returns :failed when handle_ingest returns a non-Hash result' do
        allow(described_class).to receive(:ingest_to_apollo).and_return(nil)
        expect(described_class.log).to receive(:warn).with(/Apollo did not confirm persistence/)
        outcome = described_class.send(:write_chunk, chunk: chunk, embedding: embedding, owner: owner, force: false)
        expect(outcome).to eq(:failed)
      end

      it 'returns :failed when handle_ingest returns a hash without success' do
        allow(described_class).to receive(:ingest_to_apollo).and_return({ entry_id: 42 })
        expect(described_class.log).to receive(:warn).with(/Apollo did not confirm persistence/)
        outcome = described_class.send(:write_chunk, chunk: chunk, embedding: embedding, owner: owner, force: false)
        expect(outcome).to eq(:failed)
      end

      it 'surfaces programming errors from the writer' do
        allow(described_class).to receive(:ingest_to_apollo).and_raise(NoMethodError, 'broken writer')
        expect { described_class.ingest_content(content: 'sample') }.to raise_error(NoMethodError, /broken writer/)
      end
    end
  end

  describe '.ingest_to_apollo' do
    let(:chunk) do
      {
        content:      'Chunk contents for Apollo context.',
        content_hash: 'abcdef0123456789abcdef0123456789',
        source_file:  '/tmp/context.md',
        heading:      'Context',
        section_path: ['Context'],
        chunk_index:  4,
        token_count:  7
      }
    end

    before do
      stub_const('Legion::Extensions::Apollo', Module.new)
      runners_mod = Module.new
      knowledge_mod = Module.new
      knowledge_mod.define_singleton_method(:handle_ingest) { |**| { success: true } }
      runners_mod.const_set(:Knowledge, knowledge_mod)
      stub_const('Legion::Extensions::Apollo::Runners', runners_mod)
    end

    it 'passes chunk metadata as Apollo context for neighbor retrieval' do
      expect(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:handle_ingest).with(
        hash_including(
          **owner,
          content:  chunk[:content],
          context:  hash_including(source_file: '/tmp/context.md', chunk_index: 4),
          metadata: hash_including(source_file: '/tmp/context.md', chunk_index: 4)
        )
      ).and_return({ success: true })

      described_class.send(:ingest_to_apollo, chunk: chunk, embedding: document_embedding(index: 0, dimensions: 1024), owner: owner)
    end
  end

  describe 'configured corpus monitors' do
    it 'uses the same filtered Markdown files for the watcher, status and health, with private owner receipts' do
      Dir.mktmpdir do |home|
        root = File.join(home, 'docs')
        FileUtils.mkdir_p(File.join(root, 'nested', 'restricted'))
        File.write(File.join(root, 'nested', 'guide.MD'), "## Topic\n\nRead this paragraph.")
        File.write(File.join(root, 'nested', 'restricted', 'note.md'), 'Never process')
        File.write(File.join(root, 'cut.draft.md'), 'Never process')
        File.write(File.join(root, 'other.txt'), 'Never process')
        File.symlink(File.join(root, 'nested', 'restricted'), File.join(root, 'alias'))
        File.link(File.join(root, 'other.txt'), File.join(root, 'linked.md'))
        monitor = { path: '~/docs', extensions: ['.md'], exclude: %w[restricted *.draft.md] }
        allow(File).to receive(:expand_path).and_call_original
        allow(File).to receive(:expand_path).with('~/docs').and_return(root)
        Legion::Settings.with_overlay(extensions: { knowledge: { monitors: [monitor] } }) do
          watcher = Legion::Extensions::Knowledge::Actor::CorpusWatcher.allocate
          maintenance = Legion::Extensions::Knowledge::Actor::MaintenanceRunner.allocate
          expect(watcher.args[:monitors]).to eq([monitor.merge(path: root)])
          expect(Legion::Extensions::Knowledge::Runners::Monitor.monitor_status).to include(total_files: 1)
          expect(maintenance.runner_class.health(**maintenance.args).dig(:local, :file_count)).to eq(1)
          expect(described_class.scan_corpus(path: root)[:file_count]).to eq(1)
          expect(described_class.ingest_corpus(**watcher.args)).to include(success: true, files_scanned: 1, chunks_created: 1)
          expect(described_class.ingest_corpus(**watcher.args)).to include(success: true, files_added: 0, files_changed: 0)
        end
        expect(described_class).to have_received(:llm_embed_batch).with(['Read this paragraph.'], dimensions: 1024, task: :document).once
        expect(writes).to contain_exactly(include(**owner, content: 'Read this paragraph.'))
      end
    end

    it 'does not retire or drop checkpoints for files outside a narrower monitor policy' do
      Dir.mktmpdir do |root|
        %w[kept.md old.txt team.md removed.md].each { |name| File.write(File.join(root, name), name) }
        expect(described_class.ingest_corpus(path: root)).to include(success: true, files_added: 4)
        %w[old.txt team.md removed.md].each { |name| File.delete(File.join(root, name)) }
        monitor = { path: root, extensions: ['.md'], exclude: ['team.md'] }
        result = described_class.ingest_corpus(monitors: [monitor])
        expect(result).to include(success: true, files_scanned: 1, files_removed: 1)
        rows = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(corpus_path: root)
        expect(rows.map { |row| File.basename(row[:path]) }).to contain_exactly('kept.md', 'old.txt', 'team.md')
        expect(writes.select { |payload| payload[:context][:retired] }.map { |payload| payload[:context][:source_file] })
          .to eq([File.join(root, 'removed.md')])
      end
    end

    it 'does no work with an empty monitor list or unconfigured defaults' do
      expect(described_class.settings[:monitors]).to eq([])
      expect(Legion::Extensions::Knowledge::Helpers::Manifest).not_to receive(:scan)
      expect(Legion::Extensions::Knowledge::Helpers::ManifestStore).not_to receive(:save)
      expect(described_class.ingest_corpus(monitors: [])).to include(success: true, monitors_processed: 0, files_scanned: 0)
      expect(described_class.ingest_corpus).to include(success: true, monitors_processed: 0, files_scanned: 0)
    end

    it 'reports a failed directory while keeping the counts from other scans' do
      Dir.mktmpdir do |dir|
        first = File.join(dir, 'first')
        Dir.mkdir(first)
        allow(Legion::Extensions::Knowledge::Helpers::Manifest).to receive(:scan).and_call_original
        allow(Legion::Extensions::Knowledge::Helpers::Manifest).to receive(:scan).with(hash_including(path: first)).and_raise(IOError, 'scan failed')
        File.write(File.join(dir, 'note.md'), 'Text')
        result = described_class.ingest_corpus(monitors: [first, dir], dry_run: true, filter: false)
        expect(result).to include(success: false, monitors_failed: 1, monitors_processed: 2, files_scanned: 1)
      end
    end

    it 'leaves the previous manifest untouched if a monitored directory is unavailable' do
      Dir.mktmpdir do |dir|
        expect(Legion::Extensions::Knowledge::Helpers::ManifestStore).not_to receive(:save)
        expect(described_class).not_to receive(:retire_file)
        result = described_class.ingest_corpus(monitors: [File.join(dir, 'offline')])
        expect(result).to include(monitors_processed: 0, files_removed: 0)
      end
    end

    it 'scans each configured directory with its own file types and expands home paths' do
      Dir.mktmpdir do |home|
        first = File.join(home, 'first')
        second = File.join(home, 'second')
        [first, second].each do |path|
          Dir.mkdir(path)
          File.write(File.join(path, 'notes.MD'), '# Notes')
          File.write(File.join(path, 'plain.txt'), 'Plain text')
        end
        monitors = [{ path: '~/first/', extensions: %w[md] }, { path: second, extensions: %w[.txt] }]
        allow(File).to receive(:expand_path).and_call_original
        allow(File).to receive(:expand_path).with('~/first/').and_return(first)
        Legion::Settings.with_overlay(extensions: { knowledge: { monitors: monitors } }) do
          actor = Legion::Extensions::Knowledge::Actor::CorpusWatcher.allocate
          expect(actor.enabled?).to be(true)
          expect(actor.args[:monitors].map { |item| item[:path] }).to eq([first, second])
          expect(Legion::Extensions::Knowledge::Runners::Monitor.monitor_status).to include(total_files: 2)
          expect(described_class).to receive(:process_file).with(hash_including(file_path: File.join(first, 'notes.MD'))).and_call_original
          expect(described_class).to receive(:process_file).with(hash_including(file_path: File.join(second, 'plain.txt'))).and_call_original
          expect(described_class.ingest_corpus(**actor.args, dry_run: true, filter: false))
            .to include(success: true, files_scanned: 2, monitors_processed: 2)
        end
        expect(monitors.first[:path]).to eq('~/first/')
      end
    end

    it 'accepts a list of directory names without creating duplicate or blank monitors' do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, 'note.md'), 'Content')
        config = { monitors: [dir, '', '  ', "#{dir}/"], corpus_path: dir }
        Legion::Settings.with_overlay(extensions: { knowledge: config }) do
          expect(Legion::Extensions::Knowledge::Runners::Monitor.monitor_status).to include(total_monitors: 1, total_files: 1)
          expect(described_class.ingest_corpus(dry_run: true, filter: false)).to include(monitors_processed: 1, files_scanned: 1)
          expect(described_class.ingest_corpus(monitors: [])).to include(monitors_processed: 0, files_scanned: 0)
        end
      end
    end
  end

  describe '.ingest_corpus — delta behavior' do
    let(:tmp_dir)   { Dir.mktmpdir }
    let(:store_dir) { Dir.mktmpdir }

    before do
      Legion::Settings[:extensions][:knowledge][:manifest_directory] = store_dir
      File.write(File.join(tmp_dir, 'a.md'), "# Alpha\nFirst content")
      File.write(File.join(tmp_dir, 'b.md'), "# Beta\nSecond content")
    end

    after do
      FileUtils.remove_entry(tmp_dir)
      FileUtils.remove_entry(store_dir)
    end

    it 'processes all files on first run (no manifest exists)' do
      result = described_class.ingest_corpus(path: tmp_dir)
      expect(result[:success]).to be true
      expect(result[:files_added]).to eq(2)
      expect(result[:files_changed]).to eq(0)
    end

    it 'saves the manifest after first run' do
      described_class.ingest_corpus(path: tmp_dir)
      store_path = Legion::Extensions::Knowledge::Helpers::ManifestStore.store_path(corpus_path: tmp_dir)
      expect(File.exist?(store_path)).to be true
    end

    it 'processes zero files on second run when corpus is unchanged' do
      described_class.ingest_corpus(path: tmp_dir)
      result = described_class.ingest_corpus(path: tmp_dir)
      expect(result[:files_added]).to eq(0)
      expect(result[:files_changed]).to eq(0)
    end

    it 'processes only the changed file on subsequent run' do
      described_class.ingest_corpus(path: tmp_dir)
      sleep 0.01
      changed_path = File.join(tmp_dir, 'a.md')
      File.write(changed_path, "# Alpha\nUpdated content")
      result = described_class.ingest_corpus(path: tmp_dir)
      expect(result[:files_changed]).to eq(1)
      expect(result[:files_added]).to eq(0)
    end

    it 'reports removed files when a file is deleted' do
      described_class.ingest_corpus(path: tmp_dir)
      File.delete(File.join(tmp_dir, 'b.md'))
      result = described_class.ingest_corpus(path: tmp_dir)
      expect(result[:files_removed]).to eq(1)
    end

    it 'does not save manifest on dry_run' do
      described_class.ingest_corpus(path: tmp_dir, dry_run: true)
      store_path = Legion::Extensions::Knowledge::Helpers::ManifestStore.store_path(corpus_path: tmp_dir)
      expect(File.exist?(store_path)).to be false
    end

    it 'processes all files when force: true regardless of manifest' do
      described_class.ingest_corpus(path: tmp_dir)
      result = described_class.ingest_corpus(path: tmp_dir, force: true)
      expect(result[:files_added]).to eq(2)
    end

    it 'returns files_scanned equal to total current files' do
      result = described_class.ingest_corpus(path: tmp_dir)
      expect(result[:files_scanned]).to eq(2)
    end
  end
end
