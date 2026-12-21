# frozen_string_literal: true

require 'spec_helper'
require 'sequel'

RSpec.describe Legion::Extensions::Knowledge::Runners::Ingest, 'corpus recovery' do
  include_context 'an identified Knowledge process'
  include_context 'a corpus writer'

  let(:path) { Dir.mktmpdir }
  let(:state) { Dir.mktmpdir }
  let(:writer) { Legion::Extensions::Apollo::Runners::Knowledge }
  let(:store) { Legion::Extensions::Knowledge::Helpers::ManifestStore }
  let(:file) { File.join(path, 'notes.txt') }

  before do
    Legion::Settings[:extensions][:knowledge][:manifest_directory] = state
    File.write(file, 'Notes for the next review')
  end

  after do
    FileUtils.remove_entry(path)
    FileUtils.remove_entry(state)
  end

  describe 'scheduled scans' do
    let(:actor) { Legion::Extensions::Knowledge::Actor::CorpusWatcher.allocate }

    before do
      Legion::Settings[:extensions][:knowledge][:monitors] = [path]
      Legion::Settings[:extensions][:knowledge][:actors][:watcher_operations_per_second] = 2
    end

    it 'paces document reads and individual Apollo writes without slowing manual jobs' do
      clock = 10.0
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { clock }
      allow(described_class).to receive(:sleep) { |delay| clock += delay }
      events = []
      allow(Digest::SHA256).to receive(:file).and_wrap_original do |call, *args|
        events << clock
        call.call(*args)
      end
      allow(writer).to receive(:handle_ingest) do |**|
        events << clock
        { success: true }
      end
      File.write(File.join(path, 'more.txt'), 'More notes')
      File.write(file, ('x' * 2048) + ('y' * 2048))
      expect(described_class.ingest_corpus(**actor.args)).to include(success: true, chunks_created: 3)
      expect(events.size).to eq(5)
      expect(events.each_cons(2).map { |a, b| b - a }).to all(be >= 0.5)
      before_manual = clock
      expect(described_class.ingest_file(file_path: file)).to include(success: true)
      expect(clock).to eq(before_manual)
    end

    it 'stops a running watcher on removal, before a pending embedding can be written' do
      allow(described_class).to receive(:sleep)
      allow(described_class).to receive(:llm_embed_batch) do
        Legion::Extensions::Knowledge::Runners::Monitor.remove_monitor(identifier: path)
        [document_embedding(index: 0, dimensions: 1024)]
      end
      expect(described_class.ingest_corpus(**actor.args)).to include(success: false, error: :stopping)
      expect(writes).to be_empty
      expect(store.load(corpus_path: path)).to be_empty
      expect(actor.enabled?).to be(false)
    end

    it 'stops during a throttle wait before opening a file' do
      allow(described_class).to receive(:sleep) { Legion::Settings[:extensions][:knowledge][:enabled] = false }
      expect(Legion::Extensions::Knowledge::Helpers::Parser).not_to receive(:parse)
      expect(described_class.ingest_corpus(**actor.args)).to include(success: false, error: :stopping)
      expect(store.load(corpus_path: path)).to be_empty
    end

    it 'reports a cancelled dry run when a monitor is removed before parsing' do
      allow(described_class).to receive(:sleep) { Legion::Settings[:extensions][:knowledge][:monitors] = [] }
      expect(Legion::Extensions::Knowledge::Helpers::Parser).not_to receive(:parse)
      expect(described_class.ingest_corpus(**actor.args, dry_run: true)).to include(success: false, error: :stopping)
    end

    it 'never paces manual work and can disable pacing on the watcher' do
      expect(described_class).not_to receive(:sleep)
      Legion::Settings[:extensions][:knowledge][:actors][:watcher_operations_per_second] = 0
      expect(described_class.ingest_corpus(**actor.args)).to include(success: true, chunks_created: 1)
    end

    it 'rejects invalid rates before touching the corpus' do
      expect(Legion::Extensions::Knowledge::Helpers::Manifest).not_to receive(:scan)
      [-1, 0.1, '1'].each do |invalid|
        Legion::Settings[:extensions][:knowledge][:actors][:watcher_operations_per_second] = invalid
        expect { described_class.ingest_corpus(**actor.args) }.to raise_error(ArgumentError, /watcher_operations_per_second/)
      end
    end
  end

  it 'requests the column width and passes the corresponding document provenance with every vector' do
    result = described_class.ingest_corpus(path: path)
    expect(result).to include(success: true, chunks_created: 1)
    expect(described_class).to have_received(:llm_embed_batch).with(['Notes for the next review'], dimensions: 1024, task: :document)
    expect(writes.first[:embedding].size).to eq(1024)
    expect(writes.first[:embedding_provenance]).to include(dimensions: 1024, task: 'document')
  end

  it 'never treats a failed owner-scoped lookup as permission to embed' do
    File.write(File.join(path, 'another.txt'), 'Should not trigger more queries')
    allow(Legion::Data).to receive(:connected?).and_return(true)
    stub_const('Legion::Data::Model::Apollo::Entry', Class.new)
    expect(Legion::Data::Model::Apollo::Entry).to receive(:where).once.and_raise(Sequel::DatabaseError, 'query failed')
    expect(described_class).not_to receive(:llm_embed_batch)
    expect(writer).not_to receive(:handle_ingest)
    expect(described_class.ingest_corpus(monitors: [path, path])).to include(success: false, monitors_failed: 1, error: :storage_unavailable)
    expect(store.load(corpus_path: path)).to be_empty
  end

  it 'retains completed files and retries a failed write without requiring a file edit' do
    File.write(File.join(path, 'ok.txt'), 'Complete')
    allow(writer).to receive(:handle_ingest) do |**payload|
      writes << payload
      { success: payload[:content] == 'Complete' }
    end
    expect(described_class.ingest_corpus(monitors: [path])).to include(success: false, files_failed: 1, chunks_created: 1, chunks_failed: 1)
    expect(store.load(corpus_path: path).map { |r| File.basename(r[:path]) }).to eq(['ok.txt'])
    allow(writer).to receive(:handle_ingest).and_return(success: true)
    expect(described_class.ingest_corpus(path: path)).to include(success: true, files_added: 1, chunks_created: 1)
    expect(described_class.ingest_corpus(path: path)).to include(files_added: 0, chunks_created: 0)
  end

  it 'preserves the last good digest after a failed extraction of a changed file' do
    described_class.ingest_corpus(path: path)
    previous = store.load(corpus_path: path)
    File.write(file, 'Edited notes')
    allow(Legion::Extensions::Knowledge::Helpers::Parser).to receive(:parse).and_return([{ error: 'extraction_failed' }])
    expect(described_class.ingest_corpus(path: path)).to include(success: false, files_failed: 1)
    expect(store.load(corpus_path: path)).to eq(previous)
    allow(Legion::Extensions::Knowledge::Helpers::Parser).to receive(:parse).and_call_original
    expect(described_class.ingest_corpus(path: path)).to include(success: true, files_changed: 1, chunks_created: 1)
  end

  it 'surfaces a failed checkpoint and safely retries it next time' do
    allow(store).to receive(:save).and_return(false)
    expect(described_class.ingest_corpus(path: path)).to include(success: false, error: :manifest_write_failed)
    allow(store).to receive(:save).and_call_original
    allow(writer).to receive(:handle_ingest).and_return(success: true, deduped: true)
    expect(described_class.ingest_corpus(path: path)).to include(success: true, chunks_skipped: 1)
    expect(store.load(corpus_path: path).size).to eq(1)
  end

  it 'rejects invalid batch settings without calling the provider or advancing the manifest' do
    expect(described_class).not_to receive(:llm_embed_batch)
    [{ batch_size: 0 }, { embedding_dimensions: -1 }].each do |config|
      Legion::Settings.with_overlay(extensions: { knowledge: { ingest: config } }) do
        expect { described_class.ingest_corpus(path: path) }.to raise_error(ArgumentError, /ingest\./)
      end
    end
    expect(store.load(corpus_path: path)).to be_empty
  end

  it 'leaves mismatched, missing and errored embeddings pending without publishing them' do
    good = document_embedding(index: 0, dimensions: 1024)
    [document_embedding(index: 0, dimensions: 1536), good.except(:embedding_provenance),
     good.merge(embedding_provenance: good[:embedding_provenance].except(:prefixes)),
     good.merge(embedding_provenance: good[:embedding_provenance].merge(dimensions: 1024.0)),
     good.merge(embedding_provenance: good[:embedding_provenance].merge(task: 'query')),
     good.merge(vector: [0.1]), { index: 0, error: 'no provider' }, nil].each do |entry|
      allow(described_class).to receive(:llm_embed_batch).and_return([entry].compact)
      expect(described_class.ingest_corpus(path: path)).to include(success: false, chunks_failed: 1)
      expect(store.load(corpus_path: path)).to be_empty
    end
    expect(writes).to be_empty
  end

  it 'retains a removal for retry if the retirement vector has the wrong width' do
    expect(described_class.ingest_corpus(path: path)).to include(success: true)
    File.delete(file)
    allow(described_class).to receive(:llm_embed_batch).and_return([document_embedding(index: 0, dimensions: 1536)])
    allow(described_class).to receive(:ingest_knowledge).and_return(success: true)
    expect(described_class.ingest_corpus(path: path)).to include(success: false, error: :retirement_failed)
    expect(described_class).not_to have_received(:ingest_knowledge)
    expect(store.load(corpus_path: path).size).to eq(1)
    allow(described_class).to receive(:llm_embed_batch).and_return([document_embedding(index: 0, dimensions: 1024)])
    expect(described_class.ingest_corpus(path: path)).to include(success: true, files_removed: 1)
    expect(described_class).to have_received(:ingest_knowledge).with(
      "Retired document: #{file}", hash_including(access_scope: 'private', identity_principal_id: 41,
                                                  embedding: have_attributes(length: 1024), embedding_provenance: hash_including(dimensions: 1024))
    )
    expect(store.load(corpus_path: path)).to be_empty
  end

  it 'does not acknowledge a file when cancellation interrupts its optional filter' do
    stopping = false
    allow(Legion::Extensions).to receive(:dispatch_allowed?).with('lex-knowledge') { !stopping }
    allow(described_class).to receive(:llm_structured) do
      stopping = true
      { data: { relevant: false, confidence: 1.0 } }
    end
    expect(described_class).not_to receive(:llm_embed_batch)
    Legion::Settings.with_overlay(extensions: { knowledge: { ingest: { filter_prompt: 'Only manuals' } } }) do
      expect(described_class.ingest_corpus(path: path)).to include(success: false, error: :stopping)
    end
    expect(store.load(corpus_path: path)).to be_empty
  end

  it 'halts after a shutdown during an embedding call and retries the unfinished file' do
    stopping = false
    allow(Legion::Extensions).to receive(:dispatch_allowed?).with('lex-knowledge') { !stopping }
    allow(described_class).to receive(:llm_embed_batch) do
      stopping = true
      [document_embedding(index: 0, dimensions: 1024)]
    end
    expect(described_class.ingest_corpus(path: path)).to include(success: false, error: :stopping)
    expect(writes).to be_empty
    expect(store.load(corpus_path: path)).to be_empty
    stopping = false
    allow(described_class).to receive(:llm_embed_batch).and_return([document_embedding(index: 0, dimensions: 1024)])
    expect(described_class.ingest_corpus(path: path)).to include(success: true, chunks_created: 1)
  end
end
