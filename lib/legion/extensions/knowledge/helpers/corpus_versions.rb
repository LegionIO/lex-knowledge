# frozen_string_literal: true

require 'legion/data'
require 'legion/extensions/knowledge/helpers/corpus_receipts'
require 'sequel/extensions/pg_json_ops'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        # A receipt belongs to a file occurrence, while a stored chunk can
        # serve several files. Only change visibility when no surviving
        # receipt still uses a displaced ID. Never rewrite stored evidence.
        class CorpusVersions
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::JSON::Helper

          def self.remote_invocable?(**)
            false
          end

          def initialize(root:, owner:, monitor: nil, **)
            @owner = owner
            @monitor = monitor
            @principal = owner.fetch(:identity_principal_id)
            @root = root
            @scope = { corpus_path: root, principal_id: @principal }
            @manifest_id = Legion::Extensions::Knowledge::Helpers::ManifestStore.manifest_id(**@scope)
          end

          def publish(previous:, completed:, paths:, reindex: false, **)
            return false unless authorized?

            if paths.any? { |path| previous[path] != completed[path] }
              saved = Legion::Extensions::Knowledge::Helpers::ManifestStore.save(**@scope, manifest: completed.values, expected: previous.values)
              return false unless saved
            end
            return true if paths.empty? || !Legion::Data.connected?

            # The file lock has already been released. A later scan can
            # repeat this projection if a process stopped after the rename.
            apply(previous: previous, completed: completed, paths: paths, reindex: reindex)
            true
          rescue Sequel::Error, IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus_versions.publish')
            # Restore the last good receipt only if this writer still owns
            # the checkpoint. Never roll back a newer scan.
            Legion::Extensions::Knowledge::Helpers::ManifestStore.save(**@scope, manifest: previous.values, expected: completed.values) if saved
            false
          end

          private

          def authorized?
            return false unless settings[:enabled] == true && @owner == Legion::Extensions::Knowledge::Helpers::CorpusIdentity.current

            !@monitor || Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors.include?(@monitor)
          end

          def apply(previous:, completed:, paths:, reindex:)
            current = occurrences(records: completed, paths: paths)
            prior = occurrences(records: previous, paths: paths)
            return if current.empty? && prior.empty?

            scope = documents
            obsolete = {}
            if reindex || repair_needed?(scope: scope, current: current, prior: prior)
              context = Sequel.pg_jsonb_op(:source_context)
              live = scope.where(is_latest: true, context.get_text('manifest_id') => @manifest_id,
                                 context.get_text('source_file') => paths).select_map(%i[id content_hash]).to_h
              obsolete = prior.merge(live).except(*current.keys)
              protect_shared(scope: scope, obsolete: obsolete) if obsolete.any?
              confirmed = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(**@scope, strict: true)
              raise IOError, 'Corpus checkpoint changed' unless confirmed == completed.values
            else
              current = current.except(*prior.keys)
              return if current.empty?
            end
            raise IOError, 'Corpus authorization changed' unless authorized?

            Legion::Data::Model::Apollo::Entry.db.transaction do
              mark(scope: scope, ids: current, latest: true, verify: obsolete.any?)
              mark(scope: scope, ids: obsolete, latest: false)
            end
          end

          # New pages publish only their new IDs. Unchanged files need just
          # a primary-key probe, including on a page with newly added files.
          def repair_needed?(scope:, current:, prior:)
            return false if prior.empty?
            return true unless prior.keys.all? { |id| current.key?(id) }

            !scope.where(id: prior.keys, is_latest: false).empty?
          end

          def protect_shared(scope:, obsolete:)
            context = Sequel.pg_jsonb_op(:source_context)
            originals = scope.where(id: obsolete.keys).exclude(context.get_text('manifest_id') => @manifest_id)
                             .select_map(:source_context).map do |value|
              value = json_load(value) if value.is_a?(String)
              value.transform_keys(&:to_sym)
            end
            receipts = Legion::Extensions::Knowledge::Helpers::CorpusReceipts.new(principal_id: @principal)
            retained = receipts.retained_ids(root: @root, original: originals, first_scan: true)
            raise IOError, 'Incomplete corpus reference coverage' unless retained

            obsolete.reject! { |id, _| retained.include?(id) }
          end

          def occurrences(records:, paths:)
            paths.each_with_object({}) do |path, ids|
              Array(records.dig(path, :occurrences)).each { |position| ids[position[:entry_id]] = position[:content_hash] }
            end
          end

          def documents
            context = Sequel.pg_jsonb_op(:source_context)
            Legion::Data::Model::Apollo::Entry.where(access_scope: 'private', identity_principal_id: @principal,
                                                     source_agent: 'lex-knowledge', source_channel: 'corpus_ingest', forget_reason: nil)
                                              .exclude(status: 'archived').exclude(context.get_text('manifest_id') => nil)
                                              .where(Sequel.|({ expires_at: nil }, Sequel[:expires_at] > ::Time.now))
          end

          def mark(scope:, ids:, latest:, verify: false)
            ids.each_slice(settings[:ingest][:batch_size]) do |pairs|
              matches = scope.where(id: pairs.map(&:first), %i[id content_hash] => pairs)
              matches.where(is_latest: !latest).update(is_latest: latest)
              raise Sequel::Error, 'Incomplete replacement revision' if verify && matches.where(is_latest: true).count != pairs.size
            end
          end
        end
      end
    end
  end
end
