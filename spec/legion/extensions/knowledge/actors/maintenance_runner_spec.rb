# frozen_string_literal: true

RSpec.describe Legion::Extensions::Knowledge::Actor::MaintenanceRunner do
  it 'is defined' do
    expect(described_class).to be_a(Class)
  end

  it 'targets the health runner function' do
    instance = described_class.allocate
    expect(instance.function).to eq('health')
  end

  it 'targets the Maintenance runner class' do
    instance = described_class.allocate
    expect(instance.runner_class).to eq(Legion::Extensions::Knowledge::Runners::Maintenance)
  end

  it 'defaults interval to 21600 seconds (6 hours)' do
    instance = described_class.allocate
    expect(instance.time).to eq(21_600)
  end

  it 'responds to enabled?' do
    instance = described_class.allocate
    expect(instance).to respond_to(:enabled?)
  end

  it 'is not enabled when no corpus_path is configured' do
    instance = described_class.allocate
    expect(instance.enabled?).to be false
  end

  it 'forwards the monitor path through the host runner boundary' do
    monitor = { path: '/tmp/docs' }
    allow(Legion::Extensions::Knowledge::Runners::Monitor).to receive(:resolve_monitors).and_return([monitor])
    expect(Legion::Runner).to receive(:run).with(
      runner_class:  Legion::Extensions::Knowledge::Runners::Maintenance,
      function:      'health',
      args:          { path: '/tmp/docs' },
      check_subtask: false,
      generate_task: false
    ).and_return(:dispatched)
    expect(described_class.allocate.runner).to eq(:dispatched)
  end

  it 'does not dispatch an empty schedule even if the timer has started' do
    actor = described_class.allocate
    Legion::Settings.with_overlay(extensions: { knowledge: { monitors: [], corpus_path: nil } }) do
      expect(actor).not_to receive(:args)
      expect(actor.runner).to be_nil
    end
  end
end
