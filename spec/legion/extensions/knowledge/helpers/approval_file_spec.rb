# frozen_string_literal: true

require 'spec_helper'
require 'support/knowledge_approvals'

RSpec.describe Legion::Extensions::Knowledge::Helpers::ApprovalFile do
  include_context 'local knowledge approvals'

  it 'persists only restrictive operator metadata and revokes without touching runtime settings' do
    expect(described_class.remote_invocable?).to be(false)
    expect(provider.current(**selector)).to be_empty
    expect(File.exist?(private_directory)).to be(false)
    expect(store.grant!(row: row, owner: owner)).to be(true)
    expect(File.stat(private_directory).mode & 0o777).to eq(0o700)
    expect(File.stat(state_path).mode & 0o777).to eq(0o600)
    expect(File.read(state_path)).not_to include(topic)
    expect(Dir.glob(File.join(root, '**', '*.json'), File::FNM_DOTMATCH)).to be_empty
    expect(provider.current(**selector).map(&:id)).to eq([row[:document_id]])
    expect(provider.current_revisions(**selector)).to eq(row[:document_id] => row[:revision])
    expect(config[:approved_sources]).to eq([])
    expect(described_class.new.revoke!(**revocation)).to be(true)
    expect(provider.current(**selector)).to be_empty
    expect(provider.current_ids(**selector)).to be_empty
  end

  it 'revokes the selected project only, even when other grants share the same agent and path' do
    other_scope = selector.merge(scope: 'b' * 64)
    other_agent = selector.merge(agent_id: 'instance-two')
    stranger = selector.merge(scope: 'c' * 64)
    expect(store.grant!(row: row, owner: owner)).to be(true)
    [other_scope, other_agent, stranger].each do |context|
      grant = provider.approval(**context, path: path, approved: true)
      expect(store.grant!(row: grant, owner: context == stranger ? '1' * 64 : owner)).to be(true)
    end
    expect(store.revision(**selection)).to eq(row[:revision])
    expect(store.revision(**selection, owner: '2' * 64)).to be_nil
    expect(store.revoke!(**revocation, owner: '2' * 64)).to be(false)
    expect(store.revoke!(**revocation, purpose: :release_check)).to be(false)
    expect(store.revoke!(**revocation, scope: other_scope[:scope])).to be(false)
    expect { store.revoke!(**revocation.except(:scope)) }.to raise_error(ArgumentError)
    expect { store.revoke!(**revocation.except(:revision)) }.to raise_error(ArgumentError)
    expect(store.revoke!(**revocation)).to be(true)
    expect(store.revision(**selection)).to be_nil
    expect(provider.current(**selector)).to be_empty
    expect(provider.current(**other_scope).size).to eq(1)
    expect(provider.current(**other_agent).size).to eq(1)
    expect(provider.current(**stranger).size).to eq(1)
  end

  it 'allows withdrawal after the source disappears or the extension is disabled' do
    expect(store.grant!(row: row, owner: owner)).to be(true)
    File.unlink(path)
    config[:enabled] = false
    expect(store.revision(**selection)).to eq(row[:revision])
    expect(store.revoke!(**revocation)).to be(true)
    expect(Legion::JSON.load(File.read(state_path))).to be_empty
  end

  it 'rolls back only the revision issued by a delayed operator command' do
    expect(store.grant!(row: row, owner: owner)).to be(true)
    stale = store.revision(**selection)
    updated = provider.approval(**selector, path: path, approved: true)
    expect(store.grant!(row: updated, owner: owner)).to be(true)
    expect(store.revoke!(**revocation, revision: stale)).to be(false)
    expect(store.revision(**selection)).to eq(updated[:revision])
    expect(provider.current_revisions(**selector)).to eq(updated[:document_id] => updated[:revision])
    expect(store.revoke!(**revocation, revision: updated[:revision])).to be(true)
    expect(provider.current_ids(**selector)).to be_empty
  end

  it 'forgets a single owner generation across projects and purposes, preserving every other grant and source' do
    other_agent = selector.merge(agent_id: 'instance-two')
    stranger = selector.merge(scope: 'b' * 64)
    other_owner = '4' * 64
    json = File.join(@directory, 'fixture.json')
    File.write(json, '{"kind":"fixture"}')
    check = provider.approval(**selector, path: json, approved: true, purpose: :release_check)
    [row, check, provider.approval(**other_agent, path: path, approved: true),
     provider.approval(**selector, scope: '3' * 64, path: path, approved: true)].each do |grant|
      expect(store.grant!(row: grant, owner: owner)).to be(true)
    end
    expect(store.grant!(row: provider.approval(**stranger, path: path, approved: true), owner: other_owner)).to be(true)
    original = File.binread(state_path)
    pending = File.join(private_directory, described_class::STAGING)
    File.write(pending, original, perm: 0o600)
    config[:approved_sources] = [row]
    config[:enabled] = false
    2.times { expect(described_class.new.erase_owner!(agent_id: selector[:agent_id], owner: owner)).to be(true) }
    expect(File.exist?(pending)).to be(false)
    expect(File.read(path)).to eq(topic)
    expect(config[:approved_sources]).to eq([row])
    survivors = Legion::JSON.load(File.read(state_path))
    expect(survivors.map { |entry| [entry[:row][:agent_id], entry[:owner]] }).to contain_exactly(
      [other_agent[:agent_id], owner], [stranger[:agent_id], other_owner]
    )
  end

  it 'proves absence without creating state and reports blocked erasure for unsafe or unreadable metadata' do
    request = { agent_id: selector[:agent_id], owner: owner }
    expect(store).to receive(:handle_exception).with(an_instance_of(Errno::ENOENT), level: :warn, operation: 'knowledge.approval_file.already_absent')
    expect(store.erase_owner!(**request)).to be(true)
    expect(File.exist?(private_directory)).to be(false)
    expect(store.grant!(row: row, owner: owner)).to be(true)
    File.chmod(0o500, private_directory)
    expect(store.erase_owner!(**request)).to be(false)
    File.chmod(0o700, private_directory)
    File.symlink(path, File.join(private_directory, described_class::STAGING))
    expect(store.erase_owner!(**request)).to be(false)
    expect(File.read(path)).to eq(topic)
    expect(provider.current_ids(**selector)).to eq([row[:document_id]])
  end

  it 'keeps duplicate configuration from reviving an operator-managed grant' do
    config[:approved_sources] = [row]
    expect(store.grant!(row: row, owner: owner)).to be(false)
    config[:approved_sources] = []
    expect(store.grant!(row: row, owner: owner)).to be(true)
    config[:approved_sources] = [row]
    expect(provider.current(**selector)).to be_empty
    expect(store.revoke!(**revocation)).to be(false)
    config[:approved_sources] = []
    expect(store.revoke!(**revocation)).to be(true)
    expect(provider.current_ids(**selector)).to be_empty
  end

  it 'refuses malformed records and changed files before activating a CLI grant' do
    expect(store.grant!(row: row, owner: 'missing owner')).to be(false)
    expect(store.grant!(row: row.merge(raw_text: topic), owner: owner)).to be(false)
    expect(store.grant!(row: row.merge(scope: 'b' * 64), owner: owner)).to be(false)
    File.write(path, 'new content')
    expect(store.grant!(row: row, owner: owner)).to be(false)
    expect(File.exist?(state_path)).to be(false)
  end

  it 'rotates the approval revision and detects a replaced source or removed store' do
    expect(store.grant!(row: row, owner: owner)).to be(true)
    replacement = provider.approval(**selector, path: path, approved: true)
    expect(store.grant!(row: replacement, owner: owner)).to be(true)
    expect(provider.current_revisions(**selector)).to eq(row[:document_id] => replacement[:revision])
    expect(replacement[:revision]).not_to eq(row[:revision])
    File.rename(path, "#{path}.old")
    File.write(path, topic)
    expect(provider.current(**selector)).to be_empty
    expect(store.grant!(row: provider.approval(**selector, path: path, approved: true), owner: owner)).to be(true)
    File.unlink(state_path)
    expect(provider.current(**selector)).to be_empty
  end

  it 'rejects an aliased or writable settings parent before creating any state' do
    outside = File.join(@directory, 'elsewhere')
    Dir.mkdir(outside)
    File.symlink(outside, root)
    expect(store.grant!(row: row, owner: owner)).to be(false)
    expect(Dir.children(outside)).to be_empty
    File.unlink(root)
    Dir.mkdir(root)
    File.chmod(0o777, root)
    expect(store.grant!(row: row, owner: owner)).to be(false)
    expect(Dir.children(root)).to be_empty
  end

  it 'rejects an unsafe or linked directory, hardlinked state, symlinked state, and oversized files' do
    expect(store.grant!(row: row, owner: owner)).to be(true)
    File.chmod(0o755, private_directory)
    expect(provider.current(**selector)).to be_empty
    File.chmod(0o700, private_directory)
    File.chmod(0o644, state_path)
    expect(provider.current_ids(**selector)).to be_empty
    File.chmod(0o600, state_path)
    copy = File.join(@directory, 'alias')
    File.link(state_path, copy)
    expect(provider.current(**selector)).to be_empty
    File.unlink(state_path)
    File.symlink(copy, state_path)
    expect(provider.current(**selector)).to be_empty
    expect(store.revoke!(**revocation)).to be(false)
    File.unlink(state_path)
    File.rename(copy, state_path)
    File.truncate(state_path, described_class::MAX_BYTES + 1)
    expect(provider.current_ids(**selector)).to be_empty
    File.rename(private_directory, copy)
    File.symlink(copy, private_directory)
    expect(store.grant!(row: row, owner: owner)).to be(false)
  end

  it 'never queues a malformed private payload, cause or raw parser excerpt' do
    expect(store.grant!(row: row, owner: owner)).to be(true)
    File.write(state_path, '{sensitive_canary')
    expect(store).to receive(:handle_exception) do |error, **details|
      expect(error).to be_a(Legion::JSON::ParseError)
      expect(error.backtrace).not_to be_empty
      expect(error.cause).to be_nil
      expect(error.data).to be_nil
      expect(error.message).not_to include('sensitive_canary')
      expect(details).to include(level: :warn, operation: 'knowledge.approval_file.parse')
    end
    expect(store.records(**selector, purpose: 'reference')).to be_nil
  end

  it 'keeps the committed state when an atomic replacement fails and ignores abandoned staging files' do
    expect(store.grant!(row: row, owner: owner)).to be(true)
    original = File.binread(state_path)
    allow(File).to receive(:rename).and_call_original
    allow(File).to receive(:rename).with(anything, state_path).and_raise(Errno::EIO, state_path)
    expect(store).to receive(:handle_exception) do |error, **details|
      expect(error).to be_a(Errno::EIO)
      expect(error.message).not_to include(root)
      expect(details).to include(level: :warn)
    end
    expect(store.revoke!(**revocation)).to be(false)
    expect(File.binread(state_path)).to eq(original)
    expect(File.exist?(File.join(private_directory, described_class::STAGING))).to be(true)
    expect(provider.current_ids(**selector)).to eq([row[:document_id]])
  end

  it 'does not lose another operator update while serializing concurrent writes' do
    grants = Array.new(3) { |number| provider.approval(**selector, scope: number.to_s * 64, path: path, approved: true) }
    writers = grants.map { |grant| Thread.new { described_class.new.grant!(row: grant, owner: owner) } }
    expect(writers.map(&:value)).to all(eq(true))
    grants.each do |grant|
      expect(provider.current_ids(**selector, scope: grant[:scope])).to eq([grant[:document_id]])
    end
  end

  it 'prevents general corpus scans and direct ingestion from exposing approval metadata via aliases' do
    expect(store.grant!(row: row, owner: owner)).to be(true)
    parser = Legion::Extensions::Knowledge::Helpers::Parser
    expect(parser.parse_text(file_path: state_path).first).to include(:error)
    expect(parser.parse(file_path: state_path).first).to include(:error)
    link = File.join(root, 'linked.md')
    File.symlink(state_path, link)
    expect(parser.parse(file_path: link).first).to include(:error)
    hardlink = File.join(root, 'hardlink.txt')
    File.link(state_path, hardlink)
    expect(parser.parse(file_path: hardlink).first).to include(:error)
    expect(Legion::Extensions::Knowledge::Helpers::Manifest.scan(path: root)).to be_empty
  end
end
