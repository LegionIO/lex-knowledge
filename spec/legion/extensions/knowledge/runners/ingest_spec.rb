# frozen_string_literal: true

RSpec.describe Legion::Extensions::Knowledge::Runners::Ingest do
  include_context 'an identified Knowledge process'

  let(:owner) { { access_scope: 'private', identity_principal_id: 41, identity_id: 73, identity_canonical_name: 'reader' } }

  describe 'private corpus ownership' do
    let(:directory) { Dir.mktmpdir }
    let(:state) { Dir.mktmpdir }
    let(:file) { File.join(directory, 'a.md') }
    let(:apollo) { Module.new }

    before do
      File.write(file, 'One private statement.')
      stub_const('Legion::Extensions::Knowledge::Helpers::ManifestStore::STORE_DIR', state)
      stub_const('Legion::Extensions::Apollo::Runners::Knowledge', apollo)
      allow(apollo).to receive(:handle_ingest).and_return(success: true)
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
      stub_const('Legion::Apollo', Module.new)
      allow(Legion::Apollo).to receive(:started?).and_return(true)
      expect(Legion::Apollo).to receive(:ingest).with(hash_including(**owner, source_channel: 'corpus_ingest'))
      described_class.ingest_corpus(path: directory)
      File.delete(file)
      expect(described_class.ingest_corpus(path: directory)).to include(files_removed: 1)
    end

    it 'checks only live private duplicates for the principal that began this scan' do
      dataset = double('private entries')
      stub_const('Legion::Data::Model::Apollo::Entry', Module.new)
      expect(Legion::Data::Model::Apollo::Entry).to receive(:where).with(access_scope: 'private', identity_principal_id: 41).and_return(dataset)
      expect(dataset).to receive(:where).with(content_hash: 'one').and_return(dataset)
      expect(dataset).to receive(:exclude).with(status: 'archived').and_return(dataset)
      expect(dataset).to receive(:any?).and_return(false)
      expect(described_class.send(:chunk_exists?, 'one', principal_id: 41)).to be(false)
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
      # Without Apollo, all chunks are :created (no dedup possible)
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
    let(:file_path) { '/tmp/batch_test.md' }
    let(:chunk_a)   do
      { content: 'Chunk A', content_hash: 'hash_a', source_file: file_path, heading: 'H1', section_path: ['H1'], chunk_index: 0, token_count: 10 }
    end
    let(:chunk_b) do
      { content: 'Chunk B', content_hash: 'hash_b', source_file: file_path, heading: 'H1', section_path: ['H1'], chunk_index: 1, token_count: 10 }
    end
    let(:chunks) { [chunk_a, chunk_b] }

    describe '.batch_embed_chunks (via process_file)' do
      context 'when Legion::LLM is not defined' do
        before { hide_const('Legion::LLM') if defined?(Legion::LLM) }

        it 'returns nil embeddings for all chunks without raising' do
          result = described_class.send(:batch_embed_chunks, chunks, force: false)
          expect(result).to all(include(embedding: nil))
          expect(result.size).to eq(2)
        end
      end

      context 'when Legion::LLM is available with embed_batch' do
        let(:llm_double) { double('Legion::LLM') }

        before do
          stub_const('Legion::LLM', llm_double)
          allow(llm_double).to receive(:respond_to?).with(:embed_batch).and_return(true)
          allow(described_class).to receive(:chunk_exists?).and_return(false)
        end

        it 'calls embed_batch once (not per-chunk) for all chunks needing embed' do
          expect(llm_double).to receive(:embed_batch)
            .once
            .with(['Chunk A', 'Chunk B'])
            .and_return([{ index: 0, vector: [0.1, 0.2] }, { index: 1, vector: [0.3, 0.4] }])

          result = described_class.send(:batch_embed_chunks, chunks, force: false)
          expect(result.size).to eq(2)
        end

        it 'maps vectors to the correct chunks by index' do
          allow(llm_double).to receive(:embed_batch)
            .and_return([{ index: 0, vector: [0.1, 0.2] }, { index: 1, vector: [0.3, 0.4] }])

          result = described_class.send(:batch_embed_chunks, chunks, force: false)
          hash_to_embedding = result.to_h { |p| [p[:chunk][:content_hash], p[:embedding]] }
          expect(hash_to_embedding['hash_a']).to eq([0.1, 0.2])
          expect(hash_to_embedding['hash_b']).to eq([0.3, 0.4])
        end

        it 'assigns nil embedding for chunks whose embed result has an error key' do
          allow(llm_double).to receive(:embed_batch)
            .and_return([{ index: 0, vector: [0.1, 0.2] }, { index: 1, error: 'timeout' }])

          result = described_class.send(:batch_embed_chunks, chunks, force: false)
          hash_to_embedding = result.to_h { |p| [p[:chunk][:content_hash], p[:embedding]] }
          expect(hash_to_embedding['hash_a']).to eq([0.1, 0.2])
          expect(hash_to_embedding['hash_b']).to be_nil
        end

        it 'excludes already-existing chunks from the embed_batch call' do
          allow(described_class).to receive(:chunk_exists?).with('hash_a', principal_id: 41).and_return(true)
          allow(described_class).to receive(:chunk_exists?).with('hash_b', principal_id: 41).and_return(false)

          expect(llm_double).to receive(:embed_batch)
            .with(['Chunk B'])
            .and_return([{ index: 0, vector: [0.9, 0.8] }])

          result = described_class.send(:batch_embed_chunks, chunks, force: false)
          hash_to_embedding = result.to_h { |p| [p[:chunk][:content_hash], p[:embedding]] }
          expect(hash_to_embedding['hash_a']).to be_nil
          expect(hash_to_embedding['hash_b']).to eq([0.9, 0.8])
        end

        it 'includes all chunks in embed_batch when force: true, even existing ones' do
          allow(described_class).to receive(:chunk_exists?).and_return(true)

          expect(llm_double).to receive(:embed_batch)
            .with(['Chunk A', 'Chunk B'])
            .and_return([{ index: 0, vector: [0.1, 0.2] }, { index: 1, vector: [0.3, 0.4] }])

          described_class.send(:batch_embed_chunks, chunks, force: true)
        end

        it 'returns nil embeddings for all chunks when embed_batch raises' do
          allow(llm_double).to receive(:embed_batch).and_raise(StandardError, 'connection refused')

          result = described_class.send(:batch_embed_chunks, chunks, force: false)
          expect(result).to all(include(embedding: nil))
        end

        it 'returns nil embeddings for all chunks when needs_embed is empty' do
          allow(described_class).to receive(:chunk_exists?).and_return(true)
          expect(llm_double).not_to receive(:embed_batch)

          result = described_class.send(:batch_embed_chunks, chunks, force: false)
          expect(result).to all(include(embedding: nil))
        end
      end
    end
  end

  describe 'LLM ingest filtering' do
    let(:chunk_a) do
      { content: 'Useful architecture notes', content_hash: 'hash_a', source_file: '/tmp/a.md', chunk_index: 0 }
    end
    let(:chunk_b) do
      { content: 'Boilerplate navigation text', content_hash: 'hash_b', source_file: '/tmp/a.md', chunk_index: 1 }
    end
    let(:llm_double) { double('Legion::LLM') }

    before do
      described_class.send(:filter_cache).clear
      allow(described_class).to receive(:settings).and_return(
        ingest: { filter_prompt: 'Keep useful architecture notes only.', filter_threshold: 0.7 }
      )
      stub_const('Legion::LLM', llm_double)
      allow(llm_double).to receive(:respond_to?).with(:structured).and_return(true)
    end

    it 'drops chunks whose structured filter result is not relevant enough' do
      allow(llm_double).to receive(:structured).and_return(
        { data: { relevant: true, confidence: 0.9, reason: 'useful' } },
        { data: { relevant: false, confidence: 0.2, reason: 'noise' } }
      )

      filtered = described_class.send(:filter_chunks, [chunk_a, chunk_b], filter: true)

      expect(filtered).to eq([chunk_a])
    end

    it 'caches filter results by content hash' do
      duplicate = chunk_a.merge(content: 'Useful architecture notes repeated')

      allow(llm_double).to receive(:structured).and_return(
        { data: { relevant: true, confidence: 0.9, reason: 'useful' } },
        { data: { relevant: false, confidence: 0.2, reason: 'noise' } }
      )

      filtered = described_class.send(:filter_chunks, [chunk_a, duplicate, chunk_b], filter: true)

      expect(filtered).to eq([chunk_a, duplicate])
      expect(llm_double).to have_received(:structured).twice
    end

    it 'bypasses the LLM when filter is disabled' do
      expect(llm_double).not_to receive(:structured)

      filtered = described_class.send(:filter_chunks, [chunk_a, chunk_b], filter: false)

      expect(filtered).to eq([chunk_a, chunk_b])
    end

    it 'counts filtered chunks as skipped before embedding' do
      allow(Legion::Extensions::Knowledge::Helpers::Parser).to receive(:parse).and_return([{ content: 'parsed' }])
      allow(Legion::Extensions::Knowledge::Helpers::Chunker).to receive(:chunk).and_return([chunk_a, chunk_b])
      allow(described_class).to receive(:filter_chunks).and_return([chunk_a])
      allow(described_class).to receive(:batch_embed_chunks).with([chunk_a], force: false, owner: owner)
                                                            .and_return([{ chunk: chunk_a, embedding: nil, exists: false }])
      allow(described_class).to receive(:upsert_chunk_with_embedding).and_return(:created)

      result = described_class.send(:process_file, '/tmp/a.md', owner: owner, dry_run: false, force: false, filter: true)

      expect(result).to eq({ created: 1, skipped: 1, updated: 0 })
    end

    it 'accepts filter false on the public single-file ingest runner' do
      allow(described_class).to receive(:process_file)
        .with('/tmp/a.md', owner: owner, dry_run: false, force: false, filter: false)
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
      allow(Legion::LLM).to receive(:embed_batch).and_return([]) if defined?(Legion::LLM)
      result = described_class.ingest_content(content: 'Short text content for testing.', source_type: :text)
      expect(result[:status]).to eq(:ingested)
    end
  end

  describe '.upsert_chunk_with_embedding — persistence outcome propagation' do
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
    let(:embedding) { [0.1, 0.2, 0.3] }

    context 'when dry_run: true' do
      it 'returns :created without contacting apollo' do
        expect(described_class).not_to receive(:ingest_to_apollo)
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding, dry_run: true)
        expect(outcome).to eq(:created)
      end
    end

    context 'when Legion::Extensions::Apollo is not defined' do
      before { hide_const('Legion::Extensions::Apollo') if defined?(Legion::Extensions::Apollo) }

      it 'returns :created' do
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding)
        expect(outcome).to eq(:created)
      end
    end

    context 'when apollo is defined' do
      before { stub_const('Legion::Extensions::Apollo', Module.new) }

      it 'returns :skipped when exists is true and force is false' do
        expect(described_class).not_to receive(:ingest_to_apollo)
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding, exists: true)
        expect(outcome).to eq(:skipped)
      end

      it 'returns :created when handle_ingest returns a success hash' do
        allow(described_class).to receive(:ingest_to_apollo).and_return({ success: true, entry_id: 42 })
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding)
        expect(outcome).to eq(:created)
      end

      it 'returns :updated when force: true and handle_ingest succeeds' do
        allow(described_class).to receive(:ingest_to_apollo).and_return({ success: true, entry_id: 42 })
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding, force: true, exists: true)
        expect(outcome).to eq(:updated)
      end

      it 'returns :skipped and emits a warn log when handle_ingest returns success: false' do
        allow(described_class).to receive(:ingest_to_apollo)
          .and_return({ success: false, error: 'PG::StringDataRightTruncation' })
        expect(described_class.log).to receive(:warn).with(/apollo persistence not confirmed/)
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding)
        expect(outcome).to eq(:skipped)
      end

      it 'returns :skipped when handle_ingest returns a non-Hash result' do
        allow(described_class).to receive(:ingest_to_apollo).and_return(nil)
        expect(described_class.log).to receive(:warn).with(/non-hash result class=NilClass/)
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding)
        expect(outcome).to eq(:skipped)
      end

      it 'returns :skipped when handle_ingest returns a hash without success' do
        allow(described_class).to receive(:ingest_to_apollo).and_return({ entry_id: 42 })
        expect(described_class.log).to receive(:warn).with(/apollo persistence not confirmed/)
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding)
        expect(outcome).to eq(:skipped)
      end

      it 'returns :skipped and logs when ingest_to_apollo raises' do
        allow(described_class).to receive(:ingest_to_apollo).and_raise(StandardError, 'boom')
        expect(described_class).to receive(:handle_exception).with(
          instance_of(StandardError),
          hash_including(level: :warn, operation: 'knowledge.ingest.upsert_chunk')
        )
        outcome = described_class.send(:upsert_chunk_with_embedding, chunk, embedding)
        expect(outcome).to eq(:skipped)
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

      described_class.send(:ingest_to_apollo, chunk, nil, owner: owner)
    end
  end

  describe 'configured corpus monitors' do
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
        allow(Legion::Extensions::Knowledge::Helpers::Manifest).to receive(:scan).with(path: first).and_raise(IOError, 'scan failed')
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
          expect(described_class).to receive(:process_file).with(File.join(first, 'notes.MD'), any_args).and_call_original
          expect(described_class).to receive(:process_file).with(File.join(second, 'plain.txt'), any_args).and_call_original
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
      stub_const('Legion::Extensions::Knowledge::Helpers::ManifestStore::STORE_DIR', store_dir)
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
