# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Knowledge::Runners::Ingest, 'scheduled pages' do
  include_context 'an identified Knowledge process'
  include_context 'a corpus writer'

  let(:settings) { Legion::Settings[:extensions][:knowledge] }
  let(:root) { Dir.mktmpdir }
  let(:monitor) { { path: root, extensions: ['.md'], exclude: ['restricted'] } }
  let(:store) { Legion::Extensions::Knowledge::Helpers::ManifestStore }
  let(:actor) { Legion::Extensions::Knowledge::Actor::CorpusWatcher.allocate }

  before do
    settings[:monitors] = [monitor]
    settings[:actors].merge!(watcher_page_size: 1, watcher_entry_limit: 32)
  end

  after { FileUtils.remove_entry(root) }

  def page
    described_class.ingest_corpus(**actor.args)
  end

  def write(name:, path: root)
    file = File.join(path, name)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "Fixture #{name}")
    file
  end

  def saved
    store.load(corpus_path: root, strict: true, first_scan: true).map { |row| row[:path] }
  end

  it 'processes a bounded page per monitor and validates both limits' do
    %w[a.md b.md].each { |name| write(name: name) }
    expect(page).to include(files_added: 1, files_scanned: 1)
    settings[:actors][:watcher_page_size] = -1
    expect { page }.to raise_error(ArgumentError, /watcher_page_size/)
    settings[:actors].merge!(watcher_page_size: 1, watcher_entry_limit: 0)
    expect { page }.to raise_error(ArgumentError, /watcher_entry_limit/)
  end

  it 'hashes and ingests only the first two successive documents of a 9,000-file corpus in two ticks' do
    guide = write(name: 'README.md')
    8_999.times { |index| write(name: format('guides/%04d.md', index)) }
    manifest = Legion::Extensions::Knowledge::Helpers::Manifest
    expect(manifest).to receive(:build_entry).with(guide).once.ordered.and_call_original
    expect(manifest).to receive(:build_entry).with(File.join(root, 'guides/0000.md')).once.ordered.and_call_original
    expect(page).to include(success: true, files_added: 1, files_scanned: 1)
    expect(saved).to eq([guide])
    expect(page).to include(success: true, files_added: 1, files_scanned: 1)
    expect(writes.map { |entry| entry[:content] }).to eq(['Fixture README.md', 'Fixture guides/0000.md'])
  end

  it 'starts with a root document, rotates between monitors and resumes with a new actor' do
    Dir.mktmpdir do |second|
      settings[:monitors] << { path: second, extensions: ['.md'] }
      write(name: 'a/b.md')
      write(name: 'a/a.md')
      write(name: 'restricted/no.md')
      write(name: 'ignore.txt')
      guide = write(name: 'Guide.MD')
      other = write(name: 'other.md', path: second)
      expect(page).to include(success: true, monitors_processed: 2, files_added: 2)
      expect(writes.map { |row| row[:context][:source_file] }).to eq([guide, other])
      fresh = Legion::Extensions::Knowledge::Actor::CorpusWatcher.allocate
      expect(described_class.ingest_corpus(**fresh.args)).to include(success: true, files_added: 1)
      expect(saved).to contain_exactly(guide, File.join(root, 'a/a.md'))
      expect(page).to include(success: true, files_added: 1)
      expect(saved.size).to eq(3)
      expect(writes.size).to eq(4)
    end
  end

  it 'bounds directory discovery even in trees without matching documents' do
    settings[:actors][:watcher_entry_limit] = 3
    12.times { |i| Dir.mkdir(File.join(root, format('folder%02d', i))) }
    guide = write(name: 'folder11/notes.md')
    opened = []
    allow(Dir).to receive(:children).and_wrap_original do |original, path|
      opened << path if path.start_with?(root)
      original.call(path)
    end
    expect(page).to include(files_scanned: 0)
    expect(opened.size).to be <= 4
    6.times { page }
    expect(saved).to eq([guide])
  end

  it 'never infers deletion from an incomplete page and bounds actual retirements after a complete pass' do
    old = %w[a.md b.md c.md d.md].map { |name| write(name: name) }
    expect(described_class.ingest_corpus).to include(files_added: 4)
    File.delete(*old.last(2))
    expect(page).to include(files_scanned: 1, files_removed: 0)
    expect(saved).to match_array(old)
    5.times do
      expect(page[:files_removed]).to be <= 1
      break if saved.size == 2
    end
    expect(saved).to match_array(old.first(2))
    expect(writes.count { |row| row[:context][:retired] }).to eq(2)
  end

  it 'does not advance the position when the receipt is not stored' do
    first = write(name: 'a.md')
    write(name: 'b.md')
    allow(store).to receive(:save).and_return(false)
    expect(page).to include(success: false, error: :manifest_write_failed)
    expect(saved).to be_empty
    allow(store).to receive(:save).and_call_original
    expect(page).to include(files_added: 1)
    expect(saved).to eq([first])
  end

  it 'continues after a failed file without granting it a receipt' do
    write(name: 'a.md')
    second = write(name: 'b.md')
    allow(Legion::Extensions::Knowledge::Helpers::Parser).to receive(:parse).and_call_original
    allow(Legion::Extensions::Knowledge::Helpers::Parser).to receive(:parse)
      .with(file_path: File.join(root, 'a.md')).and_return([{ error: 'unavailable' }])
    expect(page).to include(success: false, files_failed: 1)
    expect(page).to include(success: true, files_added: 1)
    expect(saved).to eq([second])
  end

  it 'advances past malformed Markdown, keeps the last good revision and retries corrected bytes' do
    first = write(name: 'a.md')
    expect(page).to include(success: true, chunks_created: 1)
    previous = store.load(corpus_path: root, strict: true).first
    File.binwrite(first, "# Guide\ncaf\xE9\n")
    second = write(name: 'b.md')
    expect(page).to include(success: false, error: :extraction_failed, files_failed: 1, chunks_created: 0)
    expect(store.load(corpus_path: root, strict: true)).to eq([previous])
    expect(page).to include(success: true, files_added: 1, chunks_created: 1)
    expect(saved).to contain_exactly(first, second)
    File.write(first, "# Guide\ncafé\n")
    expect(page).to include(success: true, files_changed: 1, chunks_created: 1)
    expect(writes.map { |row| row[:content] }).to eq(['Fixture a.md', 'Fixture b.md', 'café'])
  end

  it 'checks every heading before deduplicating or sending any part of the revision to a model' do
    first = write(name: 'a.md')
    File.write(first, "# Guide\nSame text.\n# Partner\nSame text.\n")
    settings[:ingest].merge!(filter_prompt: 'Classify', batch_size: 1)
    expect(described_class).not_to receive(:llm_structured)
    expect(described_class).not_to receive(:llm_embed_batch)
    expect(described_class).not_to receive(:missing_chunks)
    expect(Legion::Extensions::Apollo::Runners::Knowledge).not_to receive(:handle_ingest)
    expect(page).to include(success: false, error: :private_gaia_state, files_failed: 1, chunks_failed: 1, chunks_created: 0)
    expect(page).to include(success: true, files_failed: 0, files_added: 0)
    expect(described_class.ingest_file(file_path: first, force: true)).to include(success: false, error: :private_gaia_state)
    expect(saved).to eq([first])
  end

  it 'checkpoints a refused revision as skipped, continues to other files and checks the next revision again' do
    first = write(name: 'a.md')
    expect(page).to include(success: true)
    previous = store.load(corpus_path: root, strict: true).first
    File.write(first, "# Partner\nNew material.")
    second = write(name: 'b.md')
    expect(page).to include(success: false, error: :private_gaia_state)
    rows = store.load(corpus_path: root, strict: true)
    expect(rows.map { |row| row[:path] }).to eq([first])
    expect(rows.first).to include(skip_reason: 'private_gaia_state', occurrences: [])
    expect(rows.first[:sha256]).not_to eq(previous[:sha256])
    expect(page).to include(success: true, files_added: 1)
    File.write(first, "# Partners\nNew material.")
    expect(page).to include(success: true, files_changed: 1)
    expect(saved).to contain_exactly(first, second)
    expect(writes.map { |row| row[:content] }).to eq(['Fixture a.md', 'Fixture b.md', 'New material.'])
  end

  it 'preserves an independent Apollo denial and stops later batches without recording success' do
    first = write(name: 'a.md')
    File.write(first, "# Guide\nOne.\n# Appendix\nTwo.")
    settings[:ingest][:batch_size] = 1
    expect(Legion::Extensions::Apollo::Runners::Knowledge).to receive(:handle_ingest).once.and_return(success: false, error: 'private_gaia_state')
    expect(page).to include(success: false, error: :private_gaia_state, chunks_failed: 1)
    expect(described_class).to have_received(:llm_embed_batch).once
    expect(saved).to eq([first])
  end

  it 'does not advance another owner or apply an older monitor filter to a new pass' do
    first = write(name: 'a.md')
    second = write(name: 'b.md')
    page
    process_identity[:db_principal_id] = 99
    page
    expect(saved).to eq([first])
    process_identity[:db_principal_id] = 41
    settings[:monitors] = [monitor.merge(exclude: ['b.md'])]
    expect(page).to include(files_added: 0, files_removed: 0)
    expect(saved).to eq([first])
    expect(writes.none? { |row| row[:context][:source_file] == second }).to be(true)
  end

  it 'keeps the current receipt when the configured root is replaced or inaccessible' do
    first = write(name: 'a.md')
    write(name: 'b.md')
    page
    Dir.mktmpdir do |backup|
      original = File.join(backup, 'original')
      File.rename(root, original)
      expect(page).to include(monitors_processed: 0)
      Dir.mkdir(root)
      expect(page).to include(success: false, error: :root_changed)
      expect(saved).to eq([first])
      expect(writes.size).to eq(1)
    end
  end

  it 'preserves old receipts through an unreadable subtree while still serving accessible documents' do
    previous = write(name: 'hidden/previous.md')
    old = write(name: 'removed.md')
    expect(described_class.ingest_corpus).to include(files_added: 2)
    File.delete(old)
    other = write(name: 'readable/note.md')
    allow(Dir).to receive(:children).and_call_original
    allow(Dir).to receive(:children).with(File.join(root, 'hidden')).and_raise(Errno::EACCES)
    expect(page).to include(success: false, error: :incomplete_walk, files_added: 1, files_removed: 0)
    expect(saved).to contain_exactly(previous, old, other)
    expect(writes.none? { |row| row[:context][:retired] }).to be(true)
  end

  %i[monitor disabled shutdown].each do |reason|
    it "stops before a write on #{reason} withdrawal and resumes the interrupted page" do
      shutdown = false
      allow(Legion::Settings).to receive(:[]).and_call_original
      allow(Legion::Settings).to receive(:[]).with(:client) { { shutting_down: shutdown } }
      first = write(name: 'a.md')
      second = write(name: 'b.md')
      expect(page).to include(files_added: 1)
      withdrawn = false
      allow(described_class).to receive(:llm_embed_batch) do |texts, dimensions:, **|
        unless withdrawn
          case reason
          when :monitor then settings[:monitors] = []
          when :disabled then settings[:enabled] = false
          when :shutdown then shutdown = true
          end
        end
        withdrawn = true
        texts.each_index.map { |index| document_embedding(index: index, dimensions: dimensions) }
      end
      expect(page).to include(success: false, error: :stopping)
      expect(saved).to eq([first])
      expect(writes.size).to eq(1)
      settings[:monitors] = [monitor]
      settings[:enabled] = true
      shutdown = false
      expect(page).to include(success: true, files_added: 1)
      expect(saved).to contain_exactly(first, second)
    end
  end
end
