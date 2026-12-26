# frozen_string_literal: true

require 'fileutils'
require 'pathname'
require 'legion/extensions/knowledge/helpers/source_revision'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        # Owner-only CLI state. It never participates in Settings' *.json
        # merge, so removing an approval takes effect before a daemon reload.
        class ApprovalFile
          include Legion::Extensions::Knowledge::Helpers::SourceRevision

          # Serialization ceilings, independent of the configurable per-call
          # source count and individual document byte limit.
          MAX_BYTES = 256 * 1024
          DIRECTORY = '.knowledge-sources'
          FILENAME = 'approvals'
          STAGING = 'pending'
          SELECTOR = %i[agent_id scope path purpose].freeze

          def self.remote_invocable?(**)
            false
          end

          def initialize(**)
            @base = Legion::Settings::Loader.default_directories.first
            @directory = ::File.join(@base, DIRECTORY)
            @path = ::File.join(@directory, FILENAME)
            @pending = ::File.join(@directory, STAGING)
          end

          def records(agent_id:, scope:, purpose:, **)
            with_log_context(__method__) do
              unless ::File.exist?(@directory) || ::File.symlink?(@directory)
                log.debug('action=approval_records status=empty')
                return []
              end

              selected = with_directory(write: false) do
                read_entries&.filter_map do |entry|
                  row = entry[:row]
                  row if row[:agent_id] == agent_id && row[:scope] == scope && row[:purpose] == purpose
                end
              end
              log.debug { "action=approval_records available=#{!selected.nil?} selected=#{selected&.size || 0}" }
              selected
            end
          end

          def grant!(row:, owner:, **)
            with_log_context(__method__) do
              unless settings[:enabled] == true && source_revision_digest?(value: owner) && source_revision_current_record?(row: row)
                log.debug('action=grant_source status=denied')
                return false
              end

              key = row.slice(*SELECTOR)
              unless independent?(key: key)
                log.debug('action=grant_source status=skipped reason=configured')
                return false
              end

              granted = update(create: true) do |entries|
                next if entries.any? { |entry| entry[:row].slice(*SELECTOR) == key && entry[:owner] != owner }

                entries.reject! { |entry| entry[:row].slice(*SELECTOR) == key }
                entries << { owner: owner, row: row }
              end
              log.info { "action=grant_source success=#{granted}" }
              granted
            end
          end

          # Snapshot the exact managed approval to withdraw. It remains
          # withdrawable after expiry or deletion of the original document.
          def revision(agent_id:, owner:, scope:, path:, purpose:, **)
            with_log_context(__method__) do
              key = selection(agent_id: agent_id, owner: owner, scope: scope, path: path, purpose: purpose.to_s)
              unless key
                log.debug('action=approval_revision status=denied')
                return
              end

              revision = with_directory(write: false) do
                rows = read_entries&.select { |entry| entry[:owner] == owner && entry[:row].slice(*SELECTOR) == key }
                rows.first[:row][:revision].freeze if rows&.one?
              end
              log.debug { "action=approval_revision selected=#{!revision.nil?}" }
              revision
            end
          end

          # Compare inside the writer lock so a delayed rollback or withdrawal
          # cannot revoke another project or a newly issued replacement.
          def revoke!(agent_id:, owner:, scope:, path:, purpose:, revision:, **)
            with_log_context(__method__) do
              key = selection(agent_id: agent_id, owner: owner, scope: scope, path: path, purpose: purpose.to_s)
              unless key && source_revision_digest?(value: revision)
                log.debug('action=revoke_source status=denied')
                return false
              end

              revoked = update do |entries|
                entries.reject! do |entry|
                  entry[:owner] == owner && entry[:row][:revision] == revision && entry[:row].slice(*SELECTOR) == key
                end
              end
              log.info { "action=revoke_source success=#{revoked}" }
              revoked
            end
          end

          # Forget only this agent's relationship generation. This is also
          # callable by a restarted erasure job after reads have been barred.
          def erase_owner!(agent_id:, owner:, **)
            with_log_context(__method__) do
              unless source_revision_valid_scope?(agent_id: agent_id, scope: owner)
                log.debug('action=erase_approvals status=denied')
                return false
              end

              erased = update(erasing: true) do |entries|
                entries.reject! { |entry| entry[:owner] == owner && entry[:row][:agent_id] == agent_id }
              end
              log.info { "action=erase_approvals success=#{erased}" }
              erased
            end
          end

          private

          def selection(agent_id:, owner:, scope:, path:, purpose:)
            return unless source_revision_digest?(value: owner) && source_revision_valid_scope?(agent_id: agent_id, scope: scope)
            return unless source_revision_valid_path?(path: path, purpose: purpose) && ::File.directory?(@directory)

            key = source_revision_snapshot(row: { agent_id: agent_id, scope: scope, path: path, purpose: purpose })
            key if independent?(key: key)
          end

          def independent?(key:)
            configured = settings[:approved_sources]
            configured.is_a?(Array) && configured.size <= Legion::Extensions::Knowledge::MAX_APPROVALS && configured.none? do |row|
              row.is_a?(Hash) && row.slice(*SELECTOR) == key
            end
          end

          def valid_entry?(entry:)
            entry.is_a?(Hash) && entry.size == 2 && source_revision_digest?(value: entry[:owner]) && source_revision_valid_record?(row: entry[:row])
          end

          def read_entries(erasing: false)
            return [] unless erasing || ::File.exist?(@path) || ::File.symlink?(@path)
            return [] if erasing && absent?(path: @path)
            return unless safe_file?(stat: ::File.lstat(@path))

            ::File.open(@path, ::File::RDONLY | ::File::NOFOLLOW | ::File::NONBLOCK) do |file|
              next unless safe_file?(stat: file.stat) && ::File.identical?(file, @path)

              data = file.binmode.read(MAX_BYTES + 1)
              next unless data && data.bytesize <= MAX_BYTES

              decode_entries(data: data)
            end
          end

          def decode_entries(data:)
            entries = json_load(data)
            return unless entries.is_a?(Array) && entries.size <= Legion::Extensions::Knowledge::MAX_APPROVALS

            entries if entries.all? { |entry| valid_entry?(entry: entry) }
          rescue Legion::JSON::ParseError => e
            # The JSON exception carries the entire input and cause. Preserve
            # its concrete class and stack without queuing either private field.
            failure = e.class.new('Invalid local approval metadata').tap { |error| error.set_backtrace(e.backtrace) }
            handle_exception(failure, level: :warn, operation: 'knowledge.approval_file.parse')
            nil
          end

          def safe_file?(stat:, minimum: 1)
            stat.file? && stat.owned? && stat.nlink == 1 && (stat.mode & 0o777) == 0o600 && stat.size.between?(minimum, MAX_BYTES)
          end

          def absent?(path:)
            # File.exist? would also return false for inaccessible state.
            ::File.lstat(path)
            false
          rescue Errno::ENOENT => e
            handle_exception(source_revision_redact(error: e, path: path), level: :warn, operation: 'knowledge.approval_file.already_absent')
            true
          end

          def safe_ancestors?
            ::Pathname.new(@base).ascend.all? do |part|
              next false if part.symlink?
              next true unless part.exist?

              stat = part.lstat
              stat.directory? && (stat.owned? || stat.uid.zero?) && stat.mode.nobits?(0o022)
            end
          end

          def with_directory(write:, create: false, erasing: false)
            return unless safe_ancestors? && !::File.symlink?(@directory)
            return true if erasing && absent?(path: @directory)

            ::FileUtils.mkdir_p(@directory, mode: 0o700) if create
            return unless ::File.owned?(@base)

            ::File.open(@directory, ::File::RDONLY | ::File::NOFOLLOW | ::File::NONBLOCK) do |directory|
              next unless lock_directory(directory: directory, write: write)
              next unless ::File.identical?(directory, @directory) && safe_ancestors?

              yield directory
            end
          rescue SystemCallError, IOError => e
            handle_exception(source_revision_redact(error: e, path: @base), level: :warn, operation: 'knowledge.approval_file.access')
            nil
          end

          def lock_directory(directory:, write:)
            stat = directory.stat
            return false unless stat.directory? && stat.owned? && (stat.mode & 0o777) == 0o700

            directory.flock(write ? ::File::LOCK_EX : ::File::LOCK_SH | ::File::LOCK_NB)
          end

          def update(create: false, erasing: false)
            with_directory(write: true, create: create, erasing: erasing) do |directory|
              next unless discard_pending(directory: directory)

              entries = read_entries(erasing: erasing)
              next unless entries
              next erasing unless yield(entries)
              next if entries.size > Legion::Extensions::Knowledge::MAX_APPROVALS

              commit(directory: directory, bytes: json_dump(entries))
            end == true
          end

          # A writer killed before rename leaves at most one staging file.
          # Never load its contents or enumerate the directory. The old file
          # stays authoritative until an atomically completed replacement.
          def discard_pending(directory:)
            return true unless ::File.exist?(@pending) || ::File.symlink?(@pending)
            return false unless safe_file?(stat: ::File.lstat(@pending), minimum: 0)

            ::File.unlink(@pending)
            directory.fsync
            true
          end

          def commit(directory:, bytes:)
            return false if bytes.bytesize > MAX_BYTES

            flags = ::File::WRONLY | ::File::CREAT | ::File::EXCL | ::File::NOFOLLOW
            ::File.open(@pending, flags, 0o600) do |file|
              file.binmode.write(bytes)
              file.fsync
              next false unless safe_file?(stat: file.stat) && ::File.identical?(file, @pending)

              ::File.rename(@pending, @path)
              directory.fsync
              true
            end
          end
        end
      end
    end
  end
end
