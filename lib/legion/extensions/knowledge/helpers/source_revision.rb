# frozen_string_literal: true

require 'digest/sha2'
require 'time'
require 'legion/extensions/knowledge/settings'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        def self.remote_invocable?(**)
          false
        end

        # Identical checks apply to operator-created records and configured
        # approvals. Only issuance and retrieval ever open the source document.
        module SourceRevision
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          FORMATS = { 'reference' => %w[.md .txt].freeze, 'release_check' => %w[.json].freeze }.freeze
          FIELDS = %i[agent_id scope path purpose approved expires_at approval_id sha256 document_id revision].freeze
          DIGEST = /\A[0-9a-f]{64}\z/
          EXPIRY = /\A(\d{4})-(\d{2})-(\d{2})T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d{1,9})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/

          def self.remote_invocable?(**)
            false
          end

          private

          def source_revision_valid_record?(row:)
            return false unless row.is_a?(Hash) && (row.keys - FIELDS).empty? && row[:approved].equal?(true)
            return false unless source_revision_valid_scope?(agent_id: row[:agent_id], scope: row[:scope])
            return false unless source_revision_valid_path?(path: row[:path], purpose: row[:purpose])
            return false unless row[:expires_at].nil? || row[:expires_at].instance_of?(String)

            row.values_at(:sha256, :revision, :document_id, :approval_id).all? { |value| source_revision_digest?(value: value) }
          end

          def source_revision_current_record?(row:)
            return false unless source_revision_valid_record?(row: row) && source_revision_unexpired?(expires_at: row[:expires_at])

            stat = source_revision_file_stat(path: row[:path])
            stat && source_revision_valid_revision?(row: row, stat: stat)
          end

          def source_revision_snapshot(row:)
            row.transform_values { |value| value.is_a?(String) ? value.dup.freeze : value }.freeze
          end

          def source_revision_valid_scope?(agent_id:, scope:)
            return false unless source_revision_valid_string?(value: agent_id, bytes: 512) && source_revision_digest?(value: scope)

            !%w[default anonymous unknown].include?(agent_id.strip.downcase) && !agent_id.strip.empty?
          end

          def source_revision_valid_string?(value:, bytes:)
            value.instance_of?(String) && value.bytesize.between?(1, bytes) && value.valid_encoding? &&
              (value.encoding == Encoding::UTF_8 || value.ascii_only?) && !value.match?(/[[:cntrl:]]/)
          end

          def source_revision_digest?(value:)
            value.instance_of?(String) && value.ascii_only? && DIGEST.match?(value)
          end

          def source_revision_valid_path?(path:, purpose:)
            extensions = FORMATS[purpose]
            return false unless extensions && source_revision_valid_string?(value: path, bytes: 4096)

            ::File.absolute_path?(path) && ::File.absolute_path(path) == path && extensions.include?(::File.extname(path).downcase)
          end

          def source_revision_unexpired?(expires_at:)
            return true if expires_at.nil?
            return false unless expires_at.instance_of?(String) && expires_at.ascii_only?

            parts = EXPIRY.match(expires_at)
            return false unless parts && ::Date.valid_date?(*parts.captures.map(&:to_i))

            ::Time.iso8601(expires_at) > ::Time.now
          end

          def source_revision_file_stat(path:)
            limit = settings[:approved_source_bytes]
            return unless limit.is_a?(Integer) && limit.between?(1, Legion::Extensions::Knowledge::MAX_APPROVED_BYTES)
            return unless ::File.file?(path) && ::File.realpath(path) == path

            stat = ::File.lstat(path)
            stat if stat.file? && stat.owned? && stat.nlink == 1 && stat.mode.nobits?(0o022) && stat.size.between?(1, limit) && stat.readable?
          rescue IOError, SystemCallError => e
            handle_exception(source_revision_redact(error: e, path: path), level: :warn, operation: 'knowledge.approved_sources.stat')
            nil
          end

          def source_revision_redact(error:, path:)
            return error unless error.message.include?(path)

            error.exception(error.message.gsub(path, '[approved source]'))
          end

          def source_revision_fingerprint(stat:)
            [stat.dev, stat.ino, stat.size, stat.mtime.to_r.to_s, stat.ctime.to_r.to_s]
          end

          def source_revision_revision_digest(row:, stat:)
            # A same-byte replacement is still a different operator approval.
            fields = row.values_at(:agent_id, :scope, :purpose, :path, :sha256, :document_id, :expires_at, :approval_id)
            Digest::SHA256.hexdigest(json_dump([fields, source_revision_fingerprint(stat: stat)])).freeze
          end

          def source_revision_valid_revision?(row:, stat:)
            row[:revision] == source_revision_revision_digest(row: row, stat: stat)
          end
        end
      end
    end
  end
end
