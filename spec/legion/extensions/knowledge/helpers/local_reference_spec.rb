# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Knowledge::Helpers::LocalReference do
  let(:scope) { Digest::SHA256.hexdigest('local scope') }
  let(:document_id) { Digest::SHA256.hexdigest('revision') }
  let(:reference_class) do
    Class.new do
      attr_reader :id

      def initialize(scope:, text:, id:, **, &on_read)
        @scope = scope
        @text = text
        @id = id
        @on_read = on_read
        freeze
      end

      def read(scope:, **)
        return unless scope == @scope

        @on_read&.call
        @text
      end
    end
  end

  before { stub_const('Legion::Apollo::Local::Reference', reference_class) }

  def matches(text:, cues:, **)
    ref = reference_class.new(scope: scope, text: text, id: document_id)
    described_class.matches(scope: scope, reference: ref, cues: cues)
  end

  it 'keeps overlapping calls local to the approved document, its cues and its settings' do
    expect(described_class).to be_instance_of(Module)
    expect(described_class.singleton_methods(false)).to contain_exactly(:matches, :goal_support, :remote_invocable?)
    expect(described_class.remote_invocable?).to be(false)
    other_scope = Digest::SHA256.hexdigest('another scope')
    other_id = Digest::SHA256.hexdigest('another revision')
    other = reference_class.new(scope: other_scope, text: "beta\n\nbeta again", id: other_id)
    inner = nil
    ref = reference_class.new(scope: scope, text: "alpha\n\nalpha again", id: document_id) do
      Legion::Settings.with_overlay(extensions: { knowledge: { local_reference: { max_passages: 1 } } }) do
        inner = described_class.matches(scope: other_scope, reference: other, cues: ['beta'])
      end
    end

    outer = described_class.matches(scope: scope, reference: ref, cues: ['alpha'])
    expect(inner).to contain_exactly(include(document_id: other_id, matched_cues: ['beta'], excerpt: 'beta', gaia_private: true))
    expect(outer.size).to eq(2)
    expect(outer).to all(include(document_id: document_id, matched_cues: ['alpha'], gaia_private: true))
    expect(outer.map { |row| row[:excerpt] }).to eq(['alpha', 'alpha again'])
  end

  it 'reports only a scoped revision and distinct cue count to a planner' do
    ref = reference_class.new(scope: scope, text: "# Secret\nsolar\n\nsolar and temperature", id: document_id)
    request = { scope: scope, reference: ref, cues: %w[solar solar temperature] }
    expect(described_class.goal_support(**request)).to eq(document_id: document_id, matched_count: 2)
    expect(described_class.goal_support(**request, cues: ['unrelated'])).to be_nil
    expect(described_class.goal_support(**request, scope: 'b' * 64)).to be_nil
    expect(described_class.goal_support(**request, reference: nil)).to be_nil
    expect(described_class.goal_support(**request, reference: { id: document_id, content: 'solar' }.freeze)).to be_nil
  end

  it 'does not read a grant when the extension is disabled' do
    ref = reference_class.new(scope: scope, text: 'solar', id: document_id) { raise 'unexpected read' }
    Legion::Settings.with_overlay(extensions: { knowledge: { enabled: false } }) do
      expect(described_class.goal_support(scope: scope, reference: ref, cues: ['solar'], enabled: true)).to be_nil
    end
  end

  it 'keeps simultaneous passage limits isolated from each other and from the host' do
    ref = reference_class.new(scope: scope, text: "alpha\n\nalpha two\n\nalpha three", id: document_id)
    readers = [1, 2].map do |limit|
      Thread.new do
        Legion::Settings.with_overlay(extensions: { knowledge: { local_reference: { max_passages: limit } } }) do
          described_class.matches(scope: scope, reference: ref, cues: ['alpha']).size
        end
      end
    end
    expect(readers.map(&:value)).to eq([1, 2])
    expect(described_class.matches(scope: scope, reference: ref, cues: ['alpha']).size).to eq(3)
  end

  it 'reads the effective settings supplied by the host' do
    expect(described_class.settings[:local_reference]).to eq(
      max_cues: 8, max_cue_bytes: 120, max_passages: 24, excerpt_bytes: 480, overlap_bytes: 128
    )
    expect(matches(text: 'evidence', cues: ['evidence']).size).to eq(1)
  end

  it 'rejects excess cues before reading text and ignores caller overrides of the deployment limits' do
    ref = reference_class.new(scope: scope, text: 'solar', id: document_id) { raise 'unexpected read' }
    limits = { max_cues: 1, max_cue_bytes: 4 }
    Legion::Settings.with_overlay(extensions: { knowledge: { local_reference: limits } }) do
      expect(described_class.matches(scope: scope, reference: ref, cues: %w[sun moon], max_cues: 2)).to be_empty
      expect(described_class.matches(scope: scope, reference: ref, cues: ['温度'], max_cue_bytes: 12)).to be_empty
      expect(matches(text: '温度', cues: ['温']).first[:matched_cues]).to eq(['温'])
    end
    expect(matches(text: 'solar', cues: %w[solar moon]).size).to eq(1)
  end

  it 'applies configured byte widths and overlap to body windows and headings' do
    limits = { max_cue_bytes: 8, excerpt_bytes: 12, overlap_bytes: 4 }
    Legion::Settings.with_overlay(extensions: { knowledge: { local_reference: limits } }) do
      text = '123456789 alpha more text'
      row = matches(text: text, cues: ['alpha']).first
      expect(row).to include(offset: 8, excerpt: text.byteslice(8, 12))
      heading = matches(text: "# alpha\nbody and details", cues: ['alpha']).first
      expect(heading).to include(line: 1, offset: 0, excerpt: "# alpha\nbody")
    end
  end

  it 'makes progress with a four-byte window, no overlap and split Unicode characters' do
    limits = { max_cue_bytes: 4, excerpt_bytes: 4, overlap_bytes: 0 }
    Legion::Settings.with_overlay(extensions: { knowledge: { local_reference: limits } }) do
      row = matches(text: 'a🌙🌙🌙🌙猫', cues: ['猫']).first
      expect(row).to include(offset: 17, excerpt: '猫')
    end
  end

  it 'rejects malformed or unsafe configuration before consulting the approved content' do
    ref = reference_class.new(scope: scope, text: 'private', id: document_id) { raise 'unexpected read' }
    invalid = [nil, false, 'private', { max_cues: 0 }, { max_cues: 9 }, { max_cue_bytes: '4' }, { max_cue_bytes: 121 },
               { max_passages: -1 }, { max_passages: 25 }, { max_passages: 2.5 }, { excerpt_bytes: 481 },
               { overlap_bytes: -1 }, { overlap_bytes: 129 }, { excerpt_bytes: 130, overlap_bytes: 128 },
               { excerpt_bytes: 100, overlap_bytes: 0, max_cue_bytes: 101 }]
    invalid.each do |policy|
      Legion::Settings.with_overlay(extensions: { knowledge: { local_reference: policy } }) do
        expect { described_class.matches(scope: scope, reference: ref, cues: ['private']) }.to raise_error(ArgumentError, /local_reference/)
      end
    end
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
    expect(result.first[:id]).to eq(Digest::SHA256.hexdigest([document_id, 7, 0, result.first[:excerpt]].join(':')))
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
    expect(row[:excerpt].bytesize).to be <= 480
    expect(row[:excerpt]).to include('資源の回復')
    expect(text.byteslice(row[:offset], row[:excerpt].bytesize)).to eq(row[:excerpt])
  end

  it 'keeps stronger matches even when they occur beyond the first page' do
    text = "#{"rollback\n\n" * 40}rollback and compatibility"
    rows = matches(text: text, cues: %w[rollback compatibility])
    expect(rows.size).to eq(24)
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
