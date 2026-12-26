# frozen_string_literal: true

require 'securerandom'
require 'legion/apollo/local/reference'
require 'legion/extensions/knowledge/helpers/approval_file'
require 'legion/extensions/knowledge/helpers/source_revision'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        # A trusted local operator approves an exact file for a single GAIA
        # scope. Only an operator grant or explicitly configured metadata can
        # activate an approval. No watcher, task or past ingestion can do so.
        module ApprovedSources
          extend Legion::Extensions::Knowledge::Helpers::SourceRevision

          class << self
            def remote_invocable?(**)
              false
            end

            # Returns metadata for the operator's settings file. Building a
            # record does not grant access or modify any process configuration.
            def approval(agent_id:, scope:, path:, approved: false, purpose: :reference, sha256: nil, expires_at: nil, **)
              with_log_context(__method__) do
                unless approved.equal?(true) && available? && source_revision_valid_scope?(agent_id: agent_id, scope: scope)
                  log.debug('action=prepare_approval status=denied')
                  return
                end
                unless source_revision_valid_path?(path: path, purpose: purpose.to_s) &&
                       source_revision_unexpired?(expires_at: expires_at) &&
                       (sha256.nil? || source_revision_digest?(value: sha256))
                  log.debug('action=prepare_approval status=invalid')
                  return
                end

                row = { agent_id: agent_id, scope: scope, path: path, purpose: purpose.to_s, approved: true, expires_at: expires_at }.compact
                metadata = source_revision_snapshot(row: row)
                candidate = read_file(row: metadata) do |text, stat|
                  hash = Digest::SHA256.hexdigest(text)
                  next if sha256 && sha256 != hash

                  reference = Legion::Apollo::Local::Reference.approve(scope: metadata[:scope], content: text, sha256: hash, approved: true)
                  next unless reference

                  binding = metadata.merge(sha256: hash.freeze, document_id: reference.id, approval_id: SecureRandom.hex(32).freeze)
                  binding.merge(revision: source_revision_revision_digest(row: binding, stat: stat)).freeze
                end
                log.debug { "action=prepare_approval status=#{candidate ? :ready : :unavailable}" }
                candidate
              end
            end

            # Resolve just the selected revisions before the caller enters
            # its transaction. Never cache document contents across decisions.
            def current(agent_id:, scope:, purpose: :reference, **)
              with_log_context(__method__) do
                selector = { agent_id: agent_id, scope: scope, purpose: purpose.to_s }
                rows = bindings(**selector)
                if rows.empty?
                  log.debug('action=approved_sources status=empty')
                  return [].freeze
                end

                sources = rows.filter_map do |row|
                  read_file(row: row) do |text, stat|
                    next unless source_revision_valid_revision?(row: row, stat: stat)

                    reference = Legion::Apollo::Local::Reference.approve(scope: row[:scope], content: text, sha256: row[:sha256], approved: true)
                    [reference, row[:revision]] if reference && reference.id == row[:document_id]
                  end
                end
                active = current_revisions(**selector)
                current = sources.filter_map { |source, revision| source if active[source.id] == revision }.uniq(&:id).freeze
                log.debug { "action=approved_sources selected=#{rows.size} current=#{current.size}" }
                current
              end
            end

            # Check operator metadata again at commit without opening source
            # documents or enumerating directories. Reapproval rotates the token.
            def current_revisions(agent_id:, scope:, purpose: :reference, **)
              with_log_context(__method__) do
                active = bindings(agent_id: agent_id, scope: scope, purpose: purpose.to_s).each_with_object({}) do |row, revisions|
                  revisions[row[:document_id]] ||= row[:revision] if source_revision_current_record?(row: row)
                end.freeze
                log.debug { "action=current_revisions current=#{active.size}" }
                active
              end
            end

            def current_ids(agent_id:, scope:, purpose: :reference, **)
              current_revisions(agent_id: agent_id, scope: scope, purpose: purpose).keys.freeze
            end

            def current?(agent_id:, scope:, document_id:, purpose: :reference, **)
              source_revision_digest?(value: document_id) && current_ids(agent_id: agent_id, scope: scope, purpose: purpose).include?(document_id)
            end

            private

            def available?
              settings[:enabled] == true
            end

            def bindings(agent_id:, scope:, purpose:)
              return [] unless available? && source_revision_valid_scope?(agent_id: agent_id, scope: scope)

              rows = settings[:approved_sources]
              limit = settings[:approved_source_limit]
              return [] unless rows.is_a?(Array) && rows.size <= Legion::Extensions::Knowledge::MAX_APPROVALS
              return [] unless limit.is_a?(Integer) && limit.between?(1, Legion::Extensions::Knowledge::MAX_APPROVED_SOURCES)

              managed = Legion::Extensions::Knowledge::Helpers::ApprovalFile.new.records(agent_id: agent_id, scope: scope, purpose: purpose)
              return [] unless managed

              selected = (rows + managed).select do |row|
                row.is_a?(Hash) && row[:agent_id] == agent_id && row[:scope] == scope && row[:purpose] == purpose
              end
              unique_bindings(rows: selected).first(limit)
            end

            def unique_bindings(rows:)
              rows.group_by { |row| row[:path] }.values.filter_map do |group|
                next unless group.one? && source_revision_valid_record?(row: group.first)

                row = source_revision_snapshot(row: group.first)
                row if source_revision_unexpired?(expires_at: row[:expires_at])
              end
            end

            def read_file(row:)
              path = row.fetch(:path)
              before = source_revision_file_stat(path: path)
              return unless before
              return if row.key?(:revision) && !source_revision_valid_revision?(row: row, stat: before)

              ::File.open(path, ::File::RDONLY | ::File::NOFOLLOW | ::File::NONBLOCK) do |file|
                next unless file.stat.file? && source_revision_fingerprint(stat: file.stat) == source_revision_fingerprint(stat: before)

                text = file.binmode.read(before.size + 1)
                next unless text && text.bytesize == before.size

                after = source_revision_file_stat(path: path)
                next unless after && source_revision_fingerprint(stat: after) == source_revision_fingerprint(stat: before)

                yield text, after
              end
            rescue IOError, SystemCallError => e
              handle_exception(source_revision_redact(error: e, path: path), level: :warn, operation: 'knowledge.approved_sources.read')
              nil
            end
          end
        end
      end
    end
  end
end
