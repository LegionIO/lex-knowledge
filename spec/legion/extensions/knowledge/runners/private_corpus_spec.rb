# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Private Knowledge operations with the installed Data models' do
  include_context 'an identified Knowledge process'

  let(:directory) { Dir.mktmpdir }
  let(:path) { File.join(directory, 'notes.md') }
  let(:maintenance) { Legion::Extensions::Knowledge::Runners::Maintenance }

  around do |example|
    previous = Legion::Settings[:data].dup
    Dir.mktmpdir do |database|
      Legion::Settings[:data].merge!(Legion::Data::Settings.default.merge(adapter: 'sqlite', creds: { database: File.join(database, 'corpus.db') }))
      Legion::Data.setup_global
      example.run
    ensure
      Legion::Data.shutdown
      Legion::Settings[:data].replace(previous)
    end
  end

  after { FileUtils.remove_entry(directory) }

  def document(index:, text:, owner: 41, file: path, scope: 'private', status: 'confirmed', **attrs)
    context = { source_file: file, heading: 'Notes', chunk_index: index }
    Legion::Data::Model::Apollo::Entry.create(
      content: text, content_type: 'observation', source_agent: 'lex-knowledge', source_channel: 'corpus_ingest',
      source_context: Legion::JSON.dump(context), identity_principal_id: owner, access_scope: scope, status: status,
      **attrs
    )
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
