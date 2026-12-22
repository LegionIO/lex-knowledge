# frozen_string_literal: true

require 'spec_helper'
require 'support/knowledge_approvals'

RSpec.describe Legion::Extensions::Knowledge::Helpers::ApprovedSources do
  include_context 'local knowledge approvals'

  it 'keeps inactive metadata private and requires both trusted consent and live activation' do
    expect(described_class.remote_invocable?).to be(false)
    expect(Legion::Extensions::Knowledge::Helpers.remote_invocable?).to be(false)
    expect(config[:approved_sources]).to eq([])
    expect(provider.approval(**selector, path: path)).to be_nil
    expect(provider.approval(**selector, path: path, approved: 'true')).to be_nil
    expect(provider.approval(**selector, path: path, approved: true, sha256: 'b' * 64)).to be_nil
    expect(row).to be_frozen
    expect(row.values).to all(be_frozen)
    expect(row.inspect).not_to include(topic)
    expect(provider.current(**selector, approved_sources: [row])).to be_empty
    config[:approved_sources] = [row]
    items = provider.current(**selector)
    expect(items).to be_frozen
    expect(items.size).to eq(1)
    expect(items.first).to be_an_instance_of(reference_class)
    expect(items.first.read(scope: scope)).to eq(topic)
    expect(items.first.read(scope: 'b' * 64)).to be_nil
    expect(provider.current_revisions(**selector)).to eq(row[:document_id] => row[:revision])
    expect(provider.current?(**selector, document_id: row[:document_id])).to be(true)
    expect(provider.current?(**selector, document_id: nil)).to be(false)
    config[:approved_sources] = []
    expect(provider.current_ids(**selector)).to be_empty
  end

  it 'does not open a source for a stranger, different agent, disabled extension or missing Apollo' do
    config[:approved_sources] = [row]
    expect(File).not_to receive(:open).with(path, any_args)
    expect(provider.current(**selector, scope: '1' * 64)).to be_empty
    expect(provider.current(**selector, agent_id: 'instance-two')).to be_empty
    expect(provider.current(**selector, purpose: :release_check)).to be_empty
    expect(provider.current_ids(**selector)).to eq([row[:document_id]])
    config[:enabled] = false
    expect(provider.current(**selector, enabled: true)).to be_empty
    expect(provider.approval(**selector, path: path, approved: true)).to be_nil
    config[:enabled] = true
    hide_const('Legion::Apollo::Local::Reference')
    expect(provider.current(**selector)).to be_empty
  end

  it 'rejects unexpected metadata, invalid identities, duplicate bindings and stale policy fields' do
    invalid = [nil, {}, row.merge(team: 'shared'), row.merge(approved: false), row.merge(purpose: 'other'),
               row.merge(sha256: 'b' * 64), row.merge(document_id: 'b' * 64), row.merge(approval_id: 'b' * 64),
               row.merge(expires_at: '2999-01-01T00:00:00Z'), row.merge(revision: nil), row.merge(private: false)]
    invalid.each do |entry|
      config[:approved_sources] = [entry]
      expect(provider.current(**selector)).to be_empty
    end
    config[:approved_sources] = [row, row.merge(approved: false)]
    expect(provider.current(**selector)).to be_empty
    [nil, '', 'invalid', '3' * 63, { scope: scope }].each do |token|
      expect(provider.approval(**selector, scope: token, path: path, approved: true)).to be_nil
    end
    [nil, 5, '', 'anonymous', 'default', 'UNKNOWN', 'z' * 513].each do |agent|
      expect(provider.approval(**selector, agent_id: agent, path: path, approved: true)).to be_nil
    end
  end

  it 'denies malformed or expired dates and rechecks expiration without a reload' do
    options = selector.merge(path: path, approved: true)
    ['tomorrow', '2999-02-31T00:00:00Z', '2999-04-01T12:14:00', '2000-04-01T12:14:00Z', 123].each do |invalid|
      expect(provider.approval(**options, expires_at: invalid)).to be_nil
    end
    now = Time.now
    grant = provider.approval(**options, expires_at: (now + 60).utc.iso8601)
    config[:approved_sources] = [grant]
    expect(provider.current_ids(**selector)).to eq([grant[:document_id]])
    allow(Time).to receive(:now).and_return(now + 61)
    expect(provider.current(**selector)).to be_empty
    expect(provider.current_ids(**selector)).to be_empty
  end

  it 'isolates JSON release checks from the reference purpose' do
    json = File.join(@directory, 'fixture.json')
    File.write(json, '{"task":"release_review"}')
    expect(provider.approval(**selector, path: json, approved: true)).to be_nil
    expect(provider.approval(**selector, path: path, approved: true, purpose: :release_check)).to be_nil
    fixture = provider.approval(**selector, path: json, approved: true, purpose: :release_check)
    config[:approved_sources] = [row, fixture]
    expect(provider.current(**selector).map(&:id)).to eq([row[:document_id]])
    expect(provider.current(**selector, purpose: :release_check).map(&:id)).to eq([fixture[:document_id]])
    expect(provider.current(**selector, purpose: 'other')).to be_empty
  end

  it 'rejects directories, links, foreign aliases, unsafe files and non-canonical paths' do
    link = File.join(@directory, 'link.txt')
    linked_parent = File.join(@directory, 'alias')
    folder = File.join(@directory, 'folder.md')
    File.symlink(path, link)
    File.symlink(@directory, linked_parent)
    Dir.mkdir(folder)
    [link, folder, File.join(linked_parent, 'operations.md'), 'relative.md', File.join(@directory, '.', 'operations.md'),
     "invalid\0file.txt", "\xFF".b, File.join(@directory, 'missing.md')].each do |invalid|
      expect(provider.approval(**selector, path: invalid, approved: true)).to be_nil
    end
    File.chmod(0o666, path)
    expect(provider.approval(**selector, path: path, approved: true)).to be_nil
    File.chmod(0o600, path)
    File.link(path, File.join(@directory, 'copy.md'))
    expect(provider.approval(**selector, path: path, approved: true)).to be_nil
  end

  it 'limits source count, bytes and approval metadata independently of request arguments' do
    other = File.join(@directory, 'another.md')
    File.write(other, 'another source')
    config[:approved_sources] = [row, provider.approval(**selector, path: other, approved: true)]
    config[:approved_source_limit] = 1
    expect(provider.current(**selector, approved_source_limit: 2).map(&:id)).to eq([row[:document_id]])
    config[:approved_source_limit] = 9
    expect(provider.current(**selector)).to be_empty
    config[:approved_source_limit] = 1
    [0, -1, 2, '3', 262_145].each do |invalid|
      config[:approved_source_bytes] = invalid
      expect(provider.current(**selector, approved_source_bytes: 1024)).to be_empty
    end
    config[:approved_source_bytes] = 1024
    config[:approved_sources] = [row] + Array.new(128)
    expect(provider.current(**selector)).to be_empty
  end

  it 'checks the file identity before opening replacement bytes and changes the grant on reapproval' do
    config[:approved_sources] = [row]
    File.rename(path, "#{path}.old")
    File.write(path, topic)
    other = provider.approval(**selector, path: path, approved: true)
    renewed = provider.approval(**selector, path: path, approved: true)
    expect(other[:document_id]).to eq(row[:document_id])
    expect([row, other, renewed].map { |grant| grant[:revision] }.uniq.size).to eq(3)
    expect(File).not_to receive(:open).with(path, any_args)
    expect(provider.current(**selector)).to be_empty
    expect(provider.current_revisions(**selector)).to be_empty
    File.unlink(path)
    expect(provider.current(**selector)).to be_empty
  end

  it 'discards sources withdrawn during a read' do
    config[:approved_sources] = [row]
    allow(reference_class).to receive(:approve).and_wrap_original do |method, **args|
      config[:approved_sources] = []
      method.call(**args)
    end
    expect(provider.current(**selector)).to be_empty
  end

  it 'handles a real filesystem race without exposing the source name or swallowing programming failures' do
    config[:approved_sources] = [row]
    allow(File).to receive(:open).and_call_original
    allow(File).to receive(:open).with(path, any_args).and_raise(Errno::EACCES, path)
    expect(provider).to receive(:handle_exception) do |error, **details|
      expect(error).to be_a(Errno::EACCES)
      expect(error.message).not_to include(path)
      expect(error.backtrace).not_to be_empty
      expect(details).to include(level: :warn, operation: 'knowledge.approved_sources.read')
    end
    expect(provider.current(**selector)).to be_empty
    allow(File).to receive(:open).with(path, any_args).and_raise(NoMethodError, 'broken method')
    expect { provider.current(**selector) }.to raise_error(NoMethodError, /broken method/)
  end
end
