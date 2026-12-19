# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Knowledge::Helpers::LocalReference do
  let(:scope) { Digest::SHA256.hexdigest('local scope') }
  let(:document_id) { Digest::SHA256.hexdigest('revision') }
  let(:reference_class) do
    Class.new do
      attr_reader :id

      def initialize(scope:, text:, id:, **)
        @scope = scope
        @text = text
        @id = id
        freeze
      end

      def read(scope:, **)
        @text if scope == @scope
      end
    end
  end

  before { stub_const('Legion::Apollo::Local::Reference', reference_class) }

  def matches(text:, cues:, **)
    ref = reference_class.new(scope: scope, text: text, id: document_id)
    described_class.matches(scope: scope, reference: ref, cues: cues)
  end

  it 'returns exact Unicode text and ordinal locations from approved bytes only' do
    expect(File).not_to receive(:read)
    expect(Legion::Extensions::Knowledge::Runners::Ingest).not_to receive(:ingest_file)
    text = "# First\nSales.\n\n# Second\nTargets.\n\nÉnergie renouvelable.\n温度を測定します。"
    result = matches(text: text, cues: %w[ÉNERGIE 温度])
    expect(result.size).to eq(1)
    expect(result.first).to include(section: 2, paragraph: 2, line: 7, offset: 0,
                                    document_id: document_id, gaia_private: true,
                                    excerpt: "Énergie renouvelable.\n温度を測定します。")
    expect(result.first[:id]).to match(/\A[0-9a-f]{64}\z/)
  end

  it 'matches headings and retains the first paragraph as a verbatim local reference' do
    text = "# Intro\nOverview\n\n## Vélo\n\nFreins à disque.\n\nAutre paragraphe."
    result = matches(text: text, cues: %w[vélo disque])
    expect(result.size).to eq(1)
    expect(result.first).to include(section: 2, paragraph: 1, line: 4, excerpt: "## Vélo\n\nFreins à disque.")
    expect(result.first[:matched_cues]).to eq(%w[vélo disque])
  end

  it 'requires a scope-matched frozen grant and never treats lookalike hashes or file names as grants' do
    fake = { scope: scope, id: document_id, text: 'solar evidence' }
    ref = reference_class.new(scope: scope, text: 'solar', id: document_id)
    [fake, fake.freeze, '/tmp/corpus', ref.dup].each do |item|
      expect(described_class.matches(scope: scope, reference: item, cues: ['solar'])).to be_empty
    end
    expect(described_class.matches(scope: 'a' * 64, reference: ref, cues: ['solar'])).to be_empty
    hide_const('Legion::Apollo::Local::Reference')
    expect(described_class.matches(scope: scope, reference: ref, cues: ['solar'])).to be_empty
  end

  it 'uses bounded literal tokens rather than regex or partial word expansion' do
    expect(matches(text: 'capital', cues: ['api'])).to be_empty
    expect(matches(text: 'api', cues: ['.*'])).to be_empty
    expect(matches(text: 'api', cues: ['api'] * 9)).to be_empty
    expect(matches(text: 'api', cues: ["\xFF".b])).to be_empty
    expect(matches(text: 'C++ and C#', cues: ['C++', 'c++']).first[:matched_cues]).to eq(['C++'])
    expect(matches(text: 'api', cues: [])).to be_empty
  end

  it 'finds matches late in oversized paragraphs and keeps UTF-8 and the source location intact' do
    text = "#{'形式資料' * 300}資源の回復\n#{'新規' * 200}"
    row = matches(text: text, cues: ['資源の回復']).first
    expect(row[:excerpt].valid_encoding?).to be(true)
    expect(row[:excerpt].bytesize).to be <= Legion::Extensions::Knowledge::Helpers::LocalReference::EXCERPT_BYTES
    expect(row[:excerpt]).to include('資源の回復')
    expect(text.byteslice(row[:offset], row[:excerpt].bytesize)).to eq(row[:excerpt])
  end

  it 'keeps stronger matches even when they occur beyond the first page' do
    text = "#{"rollback\n\n" * 40}rollback and compatibility"
    rows = matches(text: text, cues: %w[rollback compatibility])
    expect(rows.size).to eq(Legion::Extensions::Knowledge::Helpers::LocalReference::MAX_PASSAGES)
    expect(rows.first[:matched_cues]).to eq(%w[rollback compatibility])
    expect(rows.first[:paragraph]).to eq(41)
  end

  it 'keeps windows on character boundaries when the overlap splits a four-byte codepoint' do
    text = "x#{'🌙' * 1_000} signed revision"
    row = matches(text: text, cues: ['revision']).first
    expect(row[:excerpt]).to end_with(' signed revision')
    expect(text.byteslice(row[:offset], row[:excerpt].bytesize)).to eq(row[:excerpt])
  end
end
