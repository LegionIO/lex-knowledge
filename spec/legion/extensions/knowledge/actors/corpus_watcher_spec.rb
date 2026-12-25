# frozen_string_literal: true

RSpec.describe Legion::Extensions::Knowledge::Actor::CorpusWatcher do
  let(:instance) { described_class.allocate }
  let(:monitor)  { { path: '/tmp/docs', extensions: %w[.md .txt], label: 'docs' } }

  it 'is defined' do
    expect(described_class).to be_a(Class)
  end

  it 'has runner_class pointing to Runners::Ingest' do
    expect(instance.runner_class).to eq(Legion::Extensions::Knowledge::Runners::Ingest)
  end

  it 'has the scheduled ingest_corpus function' do
    expect(instance.function).to eq('ingest_corpus')
  end

  it 'has a configurable interval' do
    expect(instance.respond_to?(:time)).to be true
  end

  it 'defaults interval to 300' do
    expect(instance.time).to eq(300)
  end

  describe '#enabled?' do
    it 'returns true when monitors are present' do
      allow(Legion::Extensions::Knowledge::Runners::Monitor)
        .to receive(:resolve_monitors).and_return([monitor])
      expect(instance.enabled?).to be true
    end

    it 'returns false when no monitors are configured' do
      allow(Legion::Extensions::Knowledge::Runners::Monitor)
        .to receive(:resolve_monitors).and_return([])
      expect(instance.enabled?).to be false
    end

    it 'returns false when resolve_monitors raises' do
      allow(Legion::Extensions::Knowledge::Runners::Monitor)
        .to receive(:resolve_monitors).and_raise(IOError, 'monitor unavailable')
      expect(instance.enabled?).to be false
    end
  end

  describe '#args' do
    it 'returns monitors hash from resolve_monitors' do
      allow(Legion::Extensions::Knowledge::Runners::Monitor)
        .to receive(:resolve_monitors).and_return([monitor])
      expect(instance.args).to eq({ monitors: [monitor], scheduled: true })
    end

    it 'returns empty monitors array when none configured' do
      allow(Legion::Extensions::Knowledge::Runners::Monitor)
        .to receive(:resolve_monitors).and_return([])
      expect(instance.args).to eq({ monitors: [], scheduled: true })
    end
  end

  it 'uses the monitor list selected by the runner' do
    allow(Legion::Extensions::Knowledge::Runners::Monitor).to receive(:resolve_monitors).and_return([monitor])
    expect(instance.args[:monitors]).to eq([monitor])
  end

  it 'surfaces unexpected errors from the scheduled monitor' do
    allow(Legion::Extensions::Knowledge::Runners::Monitor).to receive(:resolve_monitors).and_raise(NoMethodError, 'broken monitor')
    expect { instance.args }.to raise_error(NoMethodError, /broken monitor/)
    expect { instance.enabled? }.to raise_error(NoMethodError, /broken monitor/)
  end

  describe '#runner lifecycle admission' do
    # The standalone suite has no host Every implementation. Model its dispatch
    # boundary so a guard inside Ingest is observably too late.
    around do |example|
      parent = described_class.superclass
      parent.define_method(:runner) { args }
      example.run
    ensure
      parent.remove_method(:runner)
    end

    before do
      allow(Legion::Extensions::Knowledge::Runners::Monitor).to receive(:resolve_monitors).and_return([monitor])
    end

    it 'uses standalone client defaults and admits normal scheduled work without the host API' do
      expect(Legion::Settings[:client]).to be_a(Hash)
      expect(Legion::Settings[:client][:shutting_down]).to be_falsey
      expect(Legion::Extensions.respond_to?(:dispatch_allowed?)).to be false
      expect(instance.runner).to eq(monitors: [monitor], scheduled: true)
    end

    it 'does not resolve monitors or enter the parent runner during host shutdown' do
      expect(Legion::Extensions::Knowledge::Runners::Monitor).not_to receive(:resolve_monitors)
      expect(instance).not_to receive(:args)
      Legion::Settings.with_overlay(client: { shutting_down: true }) { expect(instance.runner).to be_nil }
    end

    it 'does not dispatch when the optional host lifecycle API refuses admission' do
      allow(Legion::Extensions).to receive(:dispatch_allowed?).with('lex-knowledge').and_return(false)
      expect(Legion::Extensions::Knowledge::Runners::Monitor).not_to receive(:resolve_monitors)
      expect(instance).not_to receive(:args)
      expect(instance.runner).to be_nil
    end

    it 'admits normal work after shutdown is cleared and dispatch is allowed' do
      allow(Legion::Extensions).to receive(:dispatch_allowed?).with('lex-knowledge').and_return(true)
      Legion::Settings.with_overlay(client: { shutting_down: false }) do
        expect(instance.runner).to eq(monitors: [monitor], scheduled: true)
      end
    end

    it 'propagates host lifecycle errors' do
      allow(Legion::Extensions).to receive(:dispatch_allowed?).with('lex-knowledge').and_raise(IOError, 'registry failed')
      expect { instance.runner }.to raise_error(IOError, 'registry failed')
    end
  end

  it 'does not dispatch an empty schedule even if the timer has started' do
    actor = described_class.allocate
    Legion::Settings.with_overlay(extensions: { knowledge: { monitors: [], corpus_path: nil } }) do
      expect(actor).not_to receive(:args)
      expect(actor.runner).to be_nil
    end
  end
end
