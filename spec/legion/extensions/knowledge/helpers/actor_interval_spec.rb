# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Knowledge::Helpers::ActorInterval do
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

  it 'uses the declared defaults before host setup, including when one override is present' do
    configured = {}
    allow(Legion::Settings).to receive(:[]).and_call_original
    allow(Legion::Settings).to receive(:[]).with(:extensions).and_return({ knowledge: configured })
    allow(Legion::Extensions::Knowledge).to receive(:default_settings).and_return(
      { actors: { watcher_interval: 17, maintenance_interval: 31 } }
    )
    expect(watcher.time).to eq(17)
    expect(maintenance.time).to eq(31)
    expect(configured).to be_empty

    configured[:actors] = { maintenance_interval: 27 }
    expect(watcher.time).to eq(17)
    expect(maintenance.time).to eq(27)
    expect(configured).to eq(actors: { maintenance_interval: 27 })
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

  it 'distinguishes missing actor settings from a malformed section' do
    [nil, false, 300, 'invalid', []].each do |bad|
      Legion::Settings.with_overlay(extensions: { knowledge: { actors: bad } }) do
        expect { watcher.time }.to raise_error(ArgumentError, /knowledge\.actors/)
        expect { maintenance.time }.to raise_error(ArgumentError, /knowledge\.actors/)
      end
    end
  end

  it 'lets real settings failures reach the actor engine' do
    [watcher, maintenance].each do |actor|
      allow(actor).to receive(:settings).and_raise(IOError, 'configuration read failed')
      expect { actor.time }.to raise_error(IOError, 'configuration read failed')
    end
  end
end
