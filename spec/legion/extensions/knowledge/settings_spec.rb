# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'

RSpec.describe Legion::Extensions::Knowledge, 'runtime settings' do
  it 'loads full local reference defaults without the host, preserving overrides and siblings across reloads' do
    Dir.mktmpdir do |home|
      file = File.join(home, 'test.json')
      knowledge = { enabled: false, scan_extensions: %w[.txt], local_reference: { max_cues: 2 } }
      File.write(file, Legion::JSON.dump({ extensions: { sibling: { keep: true }, knowledge: knowledge } }))
      script = <<~RUBY
        require 'legion/settings'
        Legion::Settings.load(config_file: ARGV.fetch(0), force: true)
        require 'legion/extensions/knowledge/helpers/local_reference'
        matcher = Legion::Extensions::Knowledge::Helpers::LocalReference
        abort 'first load lost overrides' unless matcher.settings[:enabled] == false && matcher.settings[:local_reference][:max_cues] == 2
        abort 'incomplete local defaults' unless matcher.settings[:local_reference][:excerpt_bytes] == 480
        abort 'overrode extensions' unless matcher.settings[:scan_extensions] == %w[.txt]
        abort 'sibling was reset' unless Legion::Settings[:extensions][:sibling][:keep]
        replay = { extensions: { knowledge: { actors: { watcher_interval: 17, watcher_operations_per_second: 0 } } } }
        File.write(ARGV.fetch(0), Legion::JSON.dump(replay))
        Legion::Settings.reload!
        abort 'reload lost defaults' unless matcher.settings[:local_reference][:max_cues] == 8 && matcher.settings[:enabled] == true
        expected = { watcher_interval: 17, maintenance_interval: 21_600, watcher_operations_per_second: 0,
                     watcher_page_size: 0, watcher_entry_limit: 256 }
        abort 'reload lost actor config' unless matcher.settings[:actors] == expected
      RUBY
      env = { 'HOME' => home, 'LEGION_DNS_BOOTSTRAP' => 'false' }
      _, error, status = Open3.capture3(env, RbConfig.ruby, '-I', File.expand_path('lib'), '-e', script, file, chdir: home)
      expect(status.success?).to be(true), error
    end
  end

  it 'honors explicit disabled and zero under the host namespace for both timers' do
    Legion::Settings.with_overlay(extensions: { knowledge: { enabled: false, monitors: ['/fixture'], actors: { watcher_operations_per_second: 0 } } }) do
      watcher = Legion::Extensions::Knowledge::Actor::CorpusWatcher.allocate
      maintenance = Legion::Extensions::Knowledge::Actor::MaintenanceRunner.allocate
      expect(watcher.enabled?).to be(false)
      expect(maintenance.enabled?).to be(false)
      expect(watcher.runner).to be_nil
      expect(maintenance.runner).to be_nil
      expect(Legion::Extensions::Knowledge::Runners::Ingest.settings[:actors][:watcher_operations_per_second]).to eq(0)
    end
  end

  it 'keeps monitor filters independent of mutable per-call values' do
    Dir.mktmpdir do |directory|
      File.write(File.join(directory, 'a.txt'), 'text')
      File.write(File.join(directory, 'b.md'), '# Markdown')
      expect(Legion::Extensions::Knowledge::Runners::Ingest.scan_corpus(path: directory)[:file_count]).to eq(2)
      Legion::Settings[:extensions][:knowledge][:scan_extensions] = %w[md]
      Legion::Settings.with_overlay(extensions: { knowledge: { corpus_path: directory } }) do
        expect(Legion::Extensions::Knowledge::Runners::Monitor.monitor_status).to include(total_files: 1)
        expect(Legion::Extensions::Knowledge::Runners::Ingest.scan_corpus(path: directory)[:files]).to eq([File.join(directory, 'b.md')])
      end
      expect(Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors).to be_empty
    end
  end
end
