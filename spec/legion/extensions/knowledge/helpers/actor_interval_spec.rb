# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Knowledge, 'actor intervals' do
  let(:watcher) { Legion::Extensions::Knowledge::Actor::CorpusWatcher.allocate }
  let(:maintenance) { Legion::Extensions::Knowledge::Actor::MaintenanceRunner.allocate }

  it 'reads live knowledge actor overrides independently and restores each schedule after the overlay' do
    Legion::Settings.with_overlay(extensions: { knowledge: { actors: { watcher_interval: 2.5 } } }) do
      expect(watcher.time).to eq(2.5)
      expect(maintenance.time).to eq(21_600)
      Legion::Settings.with_overlay(extensions: { knowledge: { actors: { maintenance_interval: 90 } } }) do
        expect(maintenance.time).to eq(90)
        expect(watcher.time).to eq(2.5)
      end
      expect(maintenance.time).to eq(21_600)
    end
    expect(watcher.time).to eq(300)
  end

  it 'rejects invalid intervals without hiding the error or changing the other schedule' do
    [nil, false, -1, 0, 0.0, '30', [], Float::NAN, Float::INFINITY, 10**400].each do |bad|
      Legion::Settings.with_overlay(extensions: { knowledge: { actors: { watcher_interval: bad } } }) do
        expect { watcher.time }.to raise_error(ArgumentError, /actors\.watcher_interval/)
        expect(maintenance.time).to eq(21_600)
      end
      Legion::Settings.with_overlay(extensions: { knowledge: { actors: { maintenance_interval: bad } } }) do
        expect { maintenance.time }.to raise_error(ArgumentError, /actors\.maintenance_interval/)
        expect(watcher.time).to eq(300)
      end
    end
  end

  it 'rejects a malformed actor section' do
    [nil, false, 300, 'invalid', []].each do |bad|
      Legion::Settings.with_overlay(extensions: { knowledge: { actors: bad } }) do
        expect { watcher.time }.to raise_error(ArgumentError, /knowledge\.actors/)
        expect { maintenance.time }.to raise_error(ArgumentError, /knowledge\.actors/)
      end
    end
  end

  it 'keeps both timers idle on clean defaults and during shutdown or refused host admission' do
    [watcher, maintenance].each do |actor|
      expect(actor).not_to receive(:args)
      expect(actor.runner).to be_nil
      Legion::Settings.with_overlay(client: { shutting_down: true }) do
        expect(actor.runner).to be_nil
      end
      allow(Legion::Extensions).to receive(:dispatch_allowed?).with('lex-knowledge').and_return(false)
      expect(actor.runner).to be_nil
    end
  end

  it 'propagates actor programming errors to the engine' do
    [watcher, maintenance].each do |actor|
      allow(actor).to receive(:enabled?).and_return(true)
      allow(actor).to receive(:args).and_raise(NoMethodError, 'broken scheduled arguments')
      expect { actor.runner }.to raise_error(NoMethodError, /broken scheduled arguments/)
    end
  end

  it 'lets real settings failures reach the actor engine' do
    [watcher, maintenance].each do |actor|
      allow(actor).to receive(:settings).and_raise(IOError, 'configuration read failed')
      expect { actor.time }.to raise_error(IOError, 'configuration read failed')
    end
  end
end
