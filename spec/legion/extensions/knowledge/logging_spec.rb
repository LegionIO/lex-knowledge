# frozen_string_literal: true

require 'spec_helper'
require 'support/knowledge_approvals'

RSpec.describe 'Knowledge operation logging' do
  let(:events) { [] }
  let(:ingest) { Legion::Extensions::Knowledge::Runners::Ingest }
  let(:query) { Legion::Extensions::Knowledge::Runners::Query }
  let(:monitor) { Legion::Extensions::Knowledge::Runners::Monitor }
  let(:maintenance) { Legion::Extensions::Knowledge::Runners::Maintenance }
  let(:manifest) { Legion::Extensions::Knowledge::Helpers::ManifestStore }
  let(:matcher) { Legion::Extensions::Knowledge::Helpers::LocalReference }

  def messages
    events.map(&:last)
  end

  def llm_calls
    events.select { |level, _, message| level == :unknown && message.start_with?('action=gaia_llm_call source=lex-knowledge ') }
  end

  before do
    allow(Legion::Logging).to receive(:emit_tagged) do |level, message, **|
      events << [level, Legion::Logging::Helper.current_log_method, message]
    end
    [ingest, query, monitor, maintenance, manifest, matcher, Legion::Extensions::Knowledge::Helpers::ApprovedSources].each do |receiver|
      logger = Legion::Logging::TaggedLogger.new(level: :debug, segments: receiver.log.segments)
      allow(receiver).to receive(:log).and_return(logger)
    end
  end

  context 'with synthetic documents and no live services' do
    include_context 'an identified Knowledge process'
    include_context 'a corpus writer'

    let(:source) { File.join(@directory, 'private-fixture.txt') }
    let(:text) { 'Fixture document reserved for the local corpus' }

    around do |example|
      Dir.mktmpdir do |directory|
        @directory = directory
        example.run
      end
    end

    before do
      allow(Legion::Data).to receive(:connected?).and_return(false)
      File.write(source, text)
    end

    it 'distinguishes a preview from processing, a durable receipt and a later unchanged checkpoint' do
      expect(ingest.ingest_corpus(path: @directory, dry_run: true)).to include(success: true, chunks_created: 1)
      expect(messages).to include(a_string_matching(/action=ingest_corpus status=preview/))
      expect(messages.grep(/status=saved|action=apollo_write/)).to be_empty
      expect(writes).to be_empty
      expect(llm_calls).to be_empty

      events.clear
      ingest.with_log_context(:caller) do
        expect(ingest.ingest_corpus(path: @directory)).to include(success: true, chunks_created: 1)
        expect(Legion::Logging::Helper.current_log_method).to eq('caller')
      end
      expect(events).to include([:debug, 'ingest_corpus', a_string_matching(/action=document status=processed/)],
                                [:info, 'save', 'action=checkpoint status=saved files=1'],
                                [:info, 'ingest_corpus', a_string_matching(/action=ingest_corpus status=completed/)])
      expect(messages.index('action=checkpoint status=saved files=1')).to be > messages.index('action=apollo_write status=confirmed deduped=false')
      expect(ingest.ingest_corpus(path: @directory)).to include(success: true, chunks_created: 0)
      expect(messages).to include('action=checkpoint status=unchanged files=1')
      expect(writes.size).to eq(1)
      expect(llm_calls.size).to eq(1)
      [text, source, process_identity[:canonical_name]].each { |value| expect(messages.join).not_to include(value) }
    end

    it 'emits one event per requested embedding batch even when the provider fails' do
      chunks = [text, '另一个文档'].map { |content| { content: content } }
      expect(ingest).to receive(:llm_embed_batch).once do |inputs, dimensions:, **|
        expect(inputs).to eq(chunks.map { |chunk| chunk[:content] })
        event = "action=gaia_llm_call source=lex-knowledge operation=batch_embed_chunks api=embed_batch items=2 dimensions=#{dimensions}"
        expect(events.last).to match([:unknown, anything, event])
        raise Legion::LLM::LLMError, 'fixture unavailable'
      end
      expect(ingest.send(:batch_embed_chunks, chunks: chunks)).to eq({})
      expect(llm_calls.size).to eq(1)
    end

    it 'logs only the submitted single-item embedding when the next item is cancelled' do
      stub_const('Legion::LLM', Module.new)
      allow(Legion::LLM).to receive(:embed)
      first = 'Résumé'
      expect(ingest).to receive(:llm_embed).once do |input, dimensions:, **|
        expect(input).to eq(first)
        event = 'action=gaia_llm_call source=lex-knowledge operation=embed_individually api=embed ' \
                "input_bytes=#{first.bytesize} index=0 dimensions=#{dimensions}"
        expect(events.last).to match([:unknown, anything, event])
        document_embedding(index: 0, dimensions: dimensions)
      end
      ingest.send(:batch_embed_chunks, chunks: [{ content: first }, { content: text }]) { false }
      expect(llm_calls.size).to eq(1)
    end

    it 'emits one structured call for a repeated hash and none when filtering is disabled' do
      chunk = { content: 'déjà vu', content_hash: 'same' }
      chunks = [chunk, chunk.dup]
      expect(ingest).to receive(:llm_structured).once do |messages:, **|
        bytes = messages.last.fetch(:content).bytesize
        expect(events.last.last).to eq("action=gaia_llm_call source=lex-knowledge operation=filter_chunk api=structured input_bytes=#{bytes}")
        { data: { relevant: true, confidence: 1.0 } }
      end
      Legion::Settings.with_overlay(extensions: { knowledge: { ingest: { filter_prompt: 'Classify' } } }) do
        expect(ingest.send(:filter_chunks, chunks: chunks, filter: false)).to eq(chunks)
        expect(llm_calls).to be_empty
        expect(ingest.send(:filter_chunks, chunks: chunks, filter: true)).to eq(chunks)
      end
      expect(llm_calls.size).to eq(1)
    end

    it 'logs the prepared chat prompt size only for synthesis, excluding the Apollo lookup' do
      allow(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:retrieve_relevant).and_return(success: true, entries: [{ content: text }])
      expect(query.retrieve(question: 'Résumé')).to include(success: true)
      expect(query.query(question: 'Résumé', synthesize: false)).to include(answer: nil)
      expect(llm_calls).to be_empty
      expect(query).to receive(:llm_chat).once do |message:, **|
        event = "action=gaia_llm_call source=lex-knowledge operation=synthesize_answer api=chat input_bytes=#{message.bytesize} references=1"
        expect(events.last).to eq([:unknown, 'query', event])
        Data.define(:message).new(message: { content: 'fixture answer' })
      end
      expect(query.query(question: 'Résumé')).to include(answer: 'fixture answer')
      expect(llm_calls.size).to eq(1)
    end

    it 'reports stale checkpoint conflicts without claiming a successful save' do
      expect(ingest.ingest_corpus(path: @directory)).to include(success: true)
      events.clear
      expect(manifest.save(corpus_path: @directory, manifest: [], expected: [])).to be(false)
      expect(events).to include([:warn, 'save', 'action=checkpoint status=failed reason=conflict'])
      expect(messages.grep(/status=saved/)).to be_empty
      expect(manifest.load(corpus_path: @directory).size).to eq(1)
    end

    it 'distinguishes an incomplete scan from the checkpoint of its successful document' do
      File.write(File.join(@directory, 'another.txt'), 'second fixture')
      allow(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:handle_ingest) do |**payload|
        payload[:content] == text ? { success: true, entry_id: 42 } : { success: false, error: 'untrusted detail' }
      end
      expect(ingest.ingest_corpus(path: @directory)).to include(success: false, files_failed: 1, chunks_created: 1)
      expect(messages).to include('action=document status=failed reason=write_failed failed=1',
                                  'action=checkpoint status=saved files=1', a_string_matching(/action=ingest_corpus status=incomplete/))
      expect(messages.join).not_to include('untrusted detail')
      expect(manifest.load(corpus_path: @directory).map { |entry| entry[:path] }).to eq([source])
    end

    it 'reports an unavailable embedding without changing the inline failure or leaking its input' do
      allow(ingest).to receive(:llm_embed_batch).and_return([])
      expect(ingest.ingest_content(content: text)).to include(success: false, status: :failed, error: :embedding_failed)
      expect(events).to include([:warn, 'ingest_content', 'action=ingest_content status=failed reason=embedding_failed failed=1'])
      expect(messages.join).not_to include(text)
      expect(writes).to be_empty
    end

    it 'reports malformed input and policy rejection without logging either source or calling a model' do
      File.binwrite(source, "Private bytes\xFF")
      expect(ingest.ingest_file(file_path: source)).to include(success: false, error: :extraction_failed)
      restricted = File.join(@directory, 'chapter.md')
      File.write(restricted, "# Partner\n#{text}")
      expect(ingest.ingest_file(file_path: restricted)).to include(success: false, error: :private_gaia_state)
      expect(messages).to include('action=document status=failed reason=extraction_failed detail=invalid_utf8',
                                  'action=document status=failed reason=private_gaia_state failed=1')
      [@directory, 'Private bytes', text, 'Partner'].each { |value| expect(messages.join).not_to include(value) }
      expect(llm_calls).to be_empty
      expect(writes).to be_empty
    end

    it 'keeps caught exceptions on the native path and restores context on a propagated programming error' do
      failure = Timeout::Error.new('synthetic provider timeout')
      allow(ingest).to receive(:llm_embed_batch).and_raise(failure)
      expect(ingest).to receive(:handle_exception).with(failure, level: :warn, operation: 'knowledge.ingest.process_sections') do
        expect(Legion::Logging::Helper.current_log_method).to eq('ingest_file')
      end
      expect(ingest.ingest_file(file_path: source)).to include(success: false, error: :ingest_failed)
      allow(ingest).to receive(:llm_embed_batch).and_raise(NoMethodError, 'broken provider')
      ingest.with_log_context(:caller) do
        expect { ingest.ingest_file(file_path: source) }.to raise_error(NoMethodError, /broken provider/)
        expect(Legion::Logging::Helper.current_log_method).to eq('caller')
      end
    end

    it 'distinguishes a refused query from a failed provider and a valid empty response' do
      expect(query.retrieve(question: text, request_identity: nil)).to include(success: false, error: 'identity_required')
      allow(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:retrieve_relevant)
        .and_return({ success: false }, { success: true, entries: [] })
      2.times { expect(query.query(question: text, synthesize: false)).to include(success: true, sources: []) }
      expect(events).to include([:warn, 'retrieve', 'action=retrieve status=skipped reason=identity_required'],
                                [:warn, 'query', 'action=apollo_retrieve status=failed'],
                                [:debug, 'query', 'action=apollo_retrieve status=completed candidates=0'])
      expect(messages.join).not_to include(text)
    end

    it 'reports ambiguous filenames as a retrieval failure without changing the public response' do
      allow(query).to receive(:source_selection).and_return(error: :ambiguous_source_label)
      inputs = { question: text, source_labels: ['guide.md'] }
      [query.retrieve(**inputs), query.query(**inputs)].each do |result|
        expect(result).to include(success: true, sources: [],
                                  metadata: include(retrieval_status: :failed, retrieval_error: :ambiguous_source_label))
      end
      %w[query retrieve].each do |name|
        expect(events).to include([:warn, name, a_string_including("action=#{name} status=failed", 'chunks=0', 'reason=ambiguous_source_label')])
        expect(messages).not_to include(a_string_including("action=#{name} status=completed"))
      end
      expect(llm_calls).to be_empty
    end

    it 'keeps a valid empty result distinct from an unavailable backend' do
      allow(query).to receive(:retrieve_chunks).and_return({ status: :completed, entries: [] }, { status: :unavailable, entries: [] })
      query.retrieve(question: text)
      query.retrieve(question: text)
      expect(messages).to include('action=retrieve status=completed chunks=0', 'action=retrieve status=unavailable chunks=0')
    end

    it 'reports watcher status, deferred monitor work and health without exposing paths' do
      expect(monitor.add_monitor(path: @directory)).to include(success: true)
      expect(monitor.monitor_status).to include(total_monitors: 1, total_files: 1)
      expect(ingest.ingest_corpus(scheduled: true)).to include(success: true, monitors_processed: 1)
      expect(maintenance.health(path: @directory)).to include(success: true)
      expect(messages).to include('action=monitor_status monitors=1 failed=0 files=1',
                                  'action=ingest_monitors status=completed processed=1 failed=0',
                                  'action=health files=1 tracked=1 indexed=0 chunks=0')
      expect(messages.join).not_to include(@directory)
    end
  end

  context 'when GAIA invokes the local helpers without a runner' do
    include_context 'local knowledge approvals'

    it 'traces approval, matching and withdrawal without disclosing the binding or evidence' do
      expect(store.grant!(row: row, owner: owner)).to be(true)
      expect(store.revision(**selection)).to eq(row[:revision])
      reference = provider.current(**selector).first
      expect(matcher.goal_support(scope: scope, reference: reference, cues: ['rollback'])).to include(matched_count: 1)
      expect(matcher.matches(scope: 'different', reference: reference, cues: ['rollback'])).to be_empty
      expect(store.revoke!(**revocation)).to be(true)
      expect(provider.current(**selector)).to be_empty
      expect(events).to include([:info, 'grant!', 'action=grant_source success=true'],
                                [:debug, 'matches', 'action=match_reference status=completed passages=1'],
                                [:debug, 'matches', 'action=match_reference status=skipped reason=unavailable'],
                                [:info, 'revoke!', 'action=revoke_source success=true'])
      [path, scope, owner, 'rollback', topic, row[:document_id], row[:revision], selector[:agent_id]].each do |private_value|
        expect(messages.join).not_to include(private_value)
      end
    end
  end
end
