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
    stub_const('Legion::Extensions::Knowledge::Helpers::ManifestStore::STORE_DIR', state)
    File.write(file, 'Notes for the next review')
  end

  after do
    FileUtils.remove_entry(path)
    FileUtils.remove_entry(state)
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
    expect(Legion::Extensions::Knowledge::Helpers::ApolloModels).to receive(:entry).once.and_raise(Sequel::DatabaseError, 'query failed')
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
