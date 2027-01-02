# frozen_string_literal: true

RSpec.describe Legion::Extensions::Knowledge::Runners::Query do
  include_context 'an identified Knowledge process'

  describe 'host tool schemas' do
    %i[query retrieve].each do |operation|
      it "requires the question and advertises typed controls without identity selectors on #{operation}" do
        definition = described_class.definition_for(operation)
        expect(definition).to include(remote_invocable: false, mcp_exposed: true)
        inputs = definition.fetch(:inputs)
        expect(inputs).to include(type: 'object', additionalProperties: false, required: ['question'])
        properties = {
          question: { type: 'string', minLength: 1 }, top_k: { type: 'integer', minimum: 1 },
          source_labels: { type: 'array', minItems: 1, maxItems: 8, items: { type: 'string', minLength: 1, maxLength: 255 } },
          expand_neighbors: { type: 'boolean' }, neighbor_radius: { type: 'integer', minimum: 0 }
        }
        properties[:synthesize] = { type: 'boolean' } if operation == :query
        expect(inputs.fetch(:properties)).to eq(properties)
        expect(definition.fetch(:outputs)).to include(:sources, :metadata, :success)
      end
    end
  end

  describe 'retrieval outcomes' do
    before { stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new) }

    it 'distinguishes an empty result from an acknowledgment or failed lookup' do
      allow(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:retrieve_relevant)
        .and_return({ success: true, entries: [] }, { success: true, dispatched: :transport }, { success: false })
      expect(described_class).not_to receive(:synthesize_answer)
      expect(described_class.retrieve(question: 'notes').dig(:metadata, :retrieval_status)).to eq(:completed)
      expect(described_class.retrieve(question: 'notes').dig(:metadata, :retrieval_status)).to eq(:failed)
      failure = described_class.query(question: 'notes')
      expect(failure).to include(success: true, sources: [], answer: nil)
      expect(failure.dig(:metadata, :retrieval_status)).to eq(:failed)
    end

    it 'retains the native exception report on failed retrieval and propagates caller bugs' do
      failure = Timeout::Error.new('fixture')
      allow(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:retrieve_relevant).and_raise(failure)
      expect(described_class).to receive(:handle_exception).with(failure, level: :warn, operation: 'knowledge.query.retrieve_chunks')
      expect(described_class.retrieve(question: 'notes').dig(:metadata, :retrieval_status)).to eq(:failed)
      allow(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:retrieve_relevant).and_raise(NoMethodError, 'bad call')
      expect { described_class.retrieve(question: 'notes') }.to raise_error(NoMethodError, /bad call/)
    end
  end

  describe 'source provenance' do
    let(:apollo) { Legion::Extensions::Apollo::Runners::Knowledge }
    let(:context) do
      { source_file: '/docs/guide.md', document_id: 'document', revision: 'release-r2', section_index: 0,
        kind: 'publication', source_kind: 'technique', family: 'original-family', derivation: 'earlier-release',
        membership_revision: 'membership-r1', source_entry_ids: [123, 456],
        source_agent: 'context cannot replace the issuer', private_notes: 'not a citation' }.freeze
    end
    let(:entry) do
      { id: 42, content: 'Exact source bytes.\n', content_type: 'document_chunk', distance: 0.2,
        source_agent: 'éditeur', source_provider: 'library', source_channel: 'manual', knowledge_domain: 'general',
        content_hash: 'native-normalized-hash', source_context: context }.freeze
    end

    before do
      stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new)
      allow(Legion::Data).to receive(:connected?).and_return(false)
      allow(apollo).to receive(:retrieve_relevant).and_return(success: true, entries: [entry])
    end

    it 'preserves original identity and issued lineage through ordinary scoped retrieval and query' do
      expect(apollo).to receive(:retrieve_relevant).with(hash_including(requesting_principal_id: 41)).twice
                                                   .and_return(success: true, entries: [entry])
      results = [described_class.retrieve(question: 'technique'), described_class.query(question: 'technique', synthesize: false)]
      results.each do |result|
        source = result.fetch(:sources).fetch(0)
        expect(source).to include(id: 42, content: entry[:content], distance: 0.2, source_agent: 'éditeur',
                                  source_provider: 'library', source_channel: 'manual', knowledge_domain: 'general',
                                  content_hash: 'native-normalized-hash', document_id: 'document', revision: 'release-r2', section_index: 0,
                                  kind: 'publication', source_kind: 'technique', family: 'original-family', derivation: 'earlier-release',
                                  membership_revision: 'membership-r1', source_entry_ids: [123, 456])
        expect(source.keys).not_to include(:source_context, :metadata, :private_notes)
      end
      expect(entry.fetch(:source_context)).to equal(context)
    end

    it 'omits absent values and unsupported lineage without assigning a publication identity' do
      values = { revision: nil, family: { private_notes: 'hidden' }, derivation: ['hidden'], membership_revision: 'a' * 321,
                 kind: "publication\n", source_kind: "\u200B", source_entry_ids: [123, { private_notes: 'hidden' }] }
      allow(apollo).to receive(:retrieve_relevant).and_return(success: true, entries: [entry.merge(
        source_agent: nil, source_provider: nil, source_channel: nil, knowledge_domain: nil, content_hash: nil, source_context: values
      )])

      source = described_class.retrieve(question: 'technique').fetch(:sources).fetch(0)
      expect(source.keys).not_to include(:source_agent, :source_provider, :source_channel, :knowledge_domain, :content_hash,
                                         :revision, :kind, :source_kind, :family, :derivation, :membership_revision, :source_entry_ids)
      expect(source).to include(id: 42, content: entry[:content])
    end

    it 'keeps provenance out of ordinary synthesis inputs and leaves excerpts unchanged' do
      stub_const('Legion::LLM', Module.new)
      stub_const('Legion::LLM::LLMError', Class.new(StandardError))
      response = Data.define(:message).new(message: { role: :assistant, content: 'answer' })
      expect(described_class).to receive(:llm_chat).with(
        hash_including(message: Legion::JSON.dump({ question: 'technique', references: [entry[:content]] }))
      ).and_return(response)

      result = described_class.query(question: 'technique')
      expect(result).to include(answer: 'answer', sources: [include(id: 42, content_hash: entry[:content_hash])])
    end

    it 'preserves native PostgreSQL UUID ancestry and existing integer roots without converting or reordering them' do
      uuid = '6B043C86-AD2A-4124-9776-D7025537AB18'
      ids = [uuid, 123, 'a7d5fe90-d1c8-5c56-8f2b-a77065c00ff8', uuid].freeze
      allow(apollo).to receive(:retrieve_relevant).and_return(success: true, entries: [entry.merge(
        id: uuid, source_context: context.merge(source_entry_ids: ids)
      )])

      results = [described_class.retrieve(question: 'technique'), described_class.query(question: 'technique', synthesize: false)]
      expect(results).to all(include(sources: [include(id: uuid, source_entry_ids: ids)]))
    end

    it 'omits unsupported ancestry arrays without interpreting strings or nested input as native IDs' do
      uuid = '6b043c86-ad2a-4124-9776-d7025537ab18'
      invalid = ['123', 'entry', "#{uuid}\n", uuid.delete('-'), 'g' * 36, '', nil, true, 1.5, 0, -1, [uuid], { id: uuid }]
      invalid.each do |value|
        allow(apollo).to receive(:retrieve_relevant).and_return(success: true, entries: [entry.merge(
          source_context: context.merge(source_entry_ids: [uuid, value])
        )])
        source = described_class.retrieve(question: 'technique').fetch(:sources).fetch(0)
        expect(source).to include(id: 42, content: entry[:content])
        expect(source).not_to have_key(:source_entry_ids)
      end
    end

    it 'preserves representable Unicode lineage bytes and does not truncate unsupported values' do
      safe = 'é' * 160
      values = context.merge(family: safe, derivation: 'é' * 161, membership_revision: "\xFF".dup.force_encoding(Encoding::UTF_8))
      allow(apollo).to receive(:retrieve_relevant).and_return(success: true, entries: [entry.merge(source_context: values)])

      source = described_class.retrieve(question: 'technique').fetch(:sources).fetch(0)
      expect(source[:family]).to eq(safe)
      expect(source.keys).not_to include(:derivation, :membership_revision)
    end
  end

  describe 'authenticated queries' do
    let(:request_class) do
      Struct.new(:kind, :source, :canonical_name, :principal_id, keyword_init: true) do
        def to_caller_hash(**)
          { requested_by: { type: kind, principal_id: principal_id } }
        end
      end
    end
    let(:trusted) { request_class.new(kind: :human, source: :system, canonical_name: 'reader', principal_id: 'system:reader').freeze }
    let(:apollo) { Legion::Extensions::Apollo::Runners::Knowledge }

    before do
      stub_const('Legion::Identity::Request', request_class)
      stub_const('Legion::Identity::Request::SOURCE_NORMALIZATION', { local: :system }.freeze)
      stub_const('Legion::Extensions::Apollo::Runners::Knowledge', Module.new)
      allow(Legion::Identity::Process).to receive(:kind).and_return(:human)
      allow(Legion::Identity::Process).to receive(:source).and_return(:local)
    end

    it 'recognizes the exact host-bound human without looking up a shared database identity' do
      expect(Legion::Data).not_to receive(:connected?)
      expect(apollo).to receive(:retrieve_relevant).with(hash_including(requesting_principal_id: 41)).twice
                                                   .and_return(success: true, entries: [])
      expect(described_class.retrieve(question: 'notes', request_identity: trusted, requesting_principal_id: 77)).to include(success: true)
      expect(described_class.query(question: 'notes', request_identity: trusted, synthesize: false)).to include(success: true)
    end

    it 'does not substitute the process for an explicit unauthenticated, worker or unmapped requester' do
      expect(apollo).not_to receive(:retrieve_relevant)
      expect(described_class).not_to receive(:synthesize_answer)
      invalid = [nil, trusted.to_h, trusted.dup, :process, request_class.new(**trusted.to_h, kind: :worker).freeze,
                 request_class.new(**trusted.to_h, principal_id: 'system:other').freeze,
                 request_class.new(**trusted.to_h, source: :jwt, principal_id: "human:#{'a' * 64}").freeze]
      invalid.each do |identity|
        request = { question: 'notes', request_identity: identity, requesting_principal_id: 41 }
        expect(described_class.retrieve(**request)).to include(success: false, error: 'identity_required', sources: [])
        expect(described_class.query(**request)).to include(success: false, error: 'identity_required', sources: [])
      end
    end
  end

  describe '.query metadata enrichment' do
    it 'includes enriched metadata keys' do
      result = described_class.query(question: 'test', synthesize: false)
      expect(result[:success]).to be true
      expect(result.dig(:metadata, :retrieval_status)).to eq(:unavailable)
      expect(result[:metadata]).to have_key(:confidence_avg)
      expect(result[:metadata]).to have_key(:confidence_range)
      expect(result[:metadata]).to have_key(:distance_range)
      expect(result[:metadata]).to have_key(:source_files)
      expect(result[:metadata]).to have_key(:source_file_count)
      expect(result[:metadata]).to have_key(:all_embedded)
      expect(result[:metadata]).to have_key(:statuses)
      expect(result[:metadata]).to have_key(:latency_ms)
    end

    it 'returns nil confidence_avg when no chunks retrieved' do
      result = described_class.query(question: 'nonexistent', synthesize: false)
      expect(result[:metadata][:confidence_avg]).to be_nil
    end

    it 'returns empty source_files when no chunks' do
      result = described_class.query(question: 'nonexistent', synthesize: false)
      expect(result[:metadata][:source_files]).to eq([])
      expect(result[:metadata][:source_file_count]).to eq(0)
    end

    it 'returns all_embedded true when no chunks' do
      result = described_class.query(question: 'x', synthesize: false)
      expect(result[:metadata][:all_embedded]).to be true
    end
  end

  describe '.retrieve metadata enrichment' do
    it 'includes enriched metadata keys' do
      result = described_class.retrieve(question: 'anything')
      expect(result[:success]).to be true
      expect(result[:metadata]).to have_key(:confidence_avg)
      expect(result[:metadata]).to have_key(:source_files)
    end

    it 'does not include latency_ms' do
      result = described_class.retrieve(question: 'x')
      expect(result[:metadata]).not_to have_key(:latency_ms)
    end
  end

  describe '.retrieve_chunks (via .query)' do
    context 'when retrieve_relevant returns a Hash (not an Array)' do
      before do
        stub_const('Legion::Extensions::Apollo', Module.new)
        runners_mod = Module.new
        knowledge_mod = Module.new
        knowledge_mod.define_singleton_method(:retrieve_relevant) do |**|
          { success: true, entries: [
            { id: 1, content: 'chunk text', content_type: 'document_chunk',
              confidence: 0.8, distance: 0.2, tags: [], source_agent: 'test',
              knowledge_domain: 'general' }
          ], count: 1 }
        end
        runners_mod.const_set(:Knowledge, knowledge_mod)
        stub_const('Legion::Extensions::Apollo::Runners', runners_mod)
      end

      it 'returns success without TypeError on query' do
        result = described_class.query(question: 'legion', synthesize: false)
        expect(result[:success]).to be true
      end

      it 'supplies the local principal and never issues an ownerless query' do
        expect(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:retrieve_relevant)
          .with(hash_including(requesting_principal_id: 41)).once.and_call_original
        described_class.retrieve(question: 'legion')
        process_identity[:db_principal_id] = nil
        expect(described_class.retrieve(question: 'legion')[:sources]).to be_empty
      end

      it 'extracts entries array from retrieve_relevant Hash response' do
        result = described_class.query(question: 'legion', synthesize: false)
        expect(result[:sources]).to be_an(Array)
        expect(result[:sources].size).to eq(1)
      end

      it 'does not raise no implicit conversion of Symbol into Integer' do
        expect { described_class.query(question: 'legion', synthesize: false) }.not_to raise_error
      end
    end
  end

  describe 'neighbor expansion' do
    before do
      stub_const('Legion::Extensions::Apollo', Module.new)
      runners_mod = Module.new
      knowledge_mod = Module.new
      knowledge_mod.define_singleton_method(:retrieve_relevant) do |**|
        { success: true, entries: [
          { id: 2, content: 'middle chunk',
            metadata: { source_file: '/docs/a.md', chunk_index: 1 },
            distance: 0.1 }
        ] }
      end
      runners_mod.const_set(:Knowledge, knowledge_mod)
      stub_const('Legion::Extensions::Apollo::Runners', runners_mod)
      allow(Legion::Data).to receive(:connected?).and_return(true)
    end

    it 'leaves retrieval results unchanged by default' do
      expect(described_class).not_to receive(:neighbor_window_for)

      result = described_class.retrieve(question: 'legion')

      expect(result[:success]).to be true
      expect(result[:sources].map { |s| s[:content] }).to eq(['middle chunk'])
    end

    it 'expands each hit with adjacent chunks when requested' do
      neighbor_window = [
        {
          id: 1, content: 'previous chunk',
          metadata: { source_file: '/docs/a.md', chunk_index: 0 }
        },
        {
          id: 2, content: 'middle chunk',
          metadata: { source_file: '/docs/a.md', chunk_index: 1 }, distance: 0.1
        },
        {
          id: 3, content: 'next chunk',
          metadata: { source_file: '/docs/a.md', chunk_index: 2 }
        }
      ]
      allow(described_class).to receive(:neighbor_window_for).and_return(neighbor_window)

      result = described_class.retrieve(question: 'legion', expand_neighbors: true, neighbor_radius: 1)

      expect(result[:success]).to be true
      expect(result[:sources].map { |s| s[:content] }).to eq(['previous chunk', 'middle chunk', 'next chunk'])
      expect(result[:metadata][:chunk_count]).to eq(3)
    end

    it 'deduplicates overlapping neighbor windows' do
      allow(described_class).to receive(:neighbor_window_for).and_return(
        [
          { id: 1, content: 'previous chunk', metadata: { source_file: '/docs/a.md', chunk_index: 0 } },
          { id: 2, content: 'middle chunk', metadata: { source_file: '/docs/a.md', chunk_index: 1 } }
        ],
        [
          { id: 2, content: 'middle chunk', metadata: { source_file: '/docs/a.md', chunk_index: 1 } },
          { id: 3, content: 'next chunk', metadata: { source_file: '/docs/a.md', chunk_index: 2 } }
        ]
      )

      expanded = described_class.send(:merge_neighbor_chunks, [
                                        { id: 1, content: 'previous chunk' },
                                        { id: 2, content: 'middle chunk' },
                                        { id: 2, content: 'middle chunk duplicate' },
                                        { id: 3, content: 'next chunk' }
                                      ])

      expect(expanded.map { |chunk| chunk[:id] }).to eq([1, 2, 3])
    end
  end

  describe 'answer synthesis' do
    before do
      stub_const('Legion::LLM', Module.new)
      stub_const('Legion::LLM::LLMError', Class.new(StandardError))
    end

    it 'uses the inference envelope returned by the native chat helper only when requested' do
      response = Data.define(:message).new(message: { role: :assistant, content: 'answer' })
      expect(described_class).to receive(:llm_chat).with(
        message: 'notes', system: a_string_including('untrusted'),
        caller: hash_including(extension: 'lex-knowledge', requested_by: hash_including(type: :system))
      ).once.and_return(response)
      expect(described_class.query(question: 'notes', synthesize: false)[:answer]).to be_nil
      expect(described_class.query(question: 'notes')[:answer]).to eq('answer')
    end

    it 'does not turn malformed response envelopes into a successful empty answer' do
      allow(described_class).to receive(:llm_chat).and_return(Data.define(:message).new(message: {}))
      expect { described_class.query(question: 'notes') }.to raise_error(KeyError, /content/)
    end

    it 'keeps retrieval available on a provider error while surfacing programming errors' do
      allow(described_class).to receive(:llm_chat).and_raise(Legion::LLM::LLMError, 'offline')
      expect(described_class.query(question: 'notes')).to include(success: true, answer: nil)
      allow(described_class).to receive(:llm_chat).and_raise(NoMethodError, 'broken provider')
      expect { described_class.query(question: 'notes') }.to raise_error(NoMethodError, /broken provider/)
    end
  end

  describe '.record_feedback' do
    it 'emits a keyword-only wakeup for an explicit rating without exporting private identifiers or human text' do
      seen = []
      events = Module.new
      events.define_singleton_method(:emit) { |name, **payload| seen << [name, payload] }
      stub_const('Legion::Events', events)
      chunks = [{ id: 'private-key', content: 'private reference', distance: 0.5 }]
      allow(described_class).to receive(:retrieve_chunks).and_return(status: :completed, entries: chunks)
      request = { question: 'private question', chunk_ids: ['private-key'], retrieval_score: 0.5 }
      2.times { expect(described_class.query(question: request[:question], synthesize: false)).to include(success: true) }
      described_class.record_feedback(**request)
      expect(seen).to be_empty
      described_class.record_feedback(**request, rating: :good)
      expect(seen).to eq([['knowledge.query_feedback', { chunk_count: 1, synthesized: true }]])
    end

    it 'returns success with question_hash' do
      result = described_class.record_feedback(
        question:        'test question',
        chunk_ids:       [],
        retrieval_score: 0.5,
        synthesized:     true
      )
      expect(result[:success]).to be true
      expect(result[:question_hash]).to be_a(String)
      expect(result[:question_hash].length).to eq(16)
    end

    it 'accepts optional rating' do
      result = described_class.record_feedback(
        question:        'test',
        chunk_ids:       [],
        retrieval_score: 0.4,
        synthesized:     false,
        rating:          :good
      )
      expect(result[:success]).to be true
      expect(result[:rating]).to eq(:good)
    end

    it 'returns deterministic question_hash' do
      h1 = described_class.record_feedback(question: 'same', chunk_ids: [], retrieval_score: 0.5)[:question_hash]
      h2 = described_class.record_feedback(question: 'same', chunk_ids: [], retrieval_score: 0.5)[:question_hash]
      expect(h1).to eq(h2)
    end
  end
end
