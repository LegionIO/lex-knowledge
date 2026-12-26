# frozen_string_literal: true

require 'legion/data'
require 'legion/extensions/knowledge/helpers/corpus_identity'
require 'sequel/extensions/pg_json_ops'

module Legion
  module Extensions
    module Knowledge
      module Runners
        module Maintenance
          include Legion::Extensions::Helpers::Lex
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          module_function

          def detect_orphans(path:, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              unless settings[:enabled] == true
                log.debug('action=detect_orphans status=skipped reason=disabled')
                return { success: false, error: :disabled }
              end

              owner = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.source_owner(request_identity: request_identity)
              unless owner
                log.warn('action=detect_orphans status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              report = orphan_report(path: path, principal_id: owner[:identity_principal_id])
              log.debug { "action=detect_orphans status=completed orphans=#{report[:orphan_count]} tracked=#{report[:total_manifest_files]}" }
              report
            rescue IOError, SystemCallError, Sequel::Error => e
              handle_exception(e, level: :warn, operation: 'knowledge.maintenance.detect_orphans', path: path)
              { success: false, error: e.message }
            end
          end

          def cleanup_orphans(path:, dry_run: true, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              unless settings[:enabled] == true
                log.debug('action=cleanup_orphans status=skipped reason=disabled')
                return { success: false, error: :disabled }
              end
              unless dry_run.equal?(true) || dry_run.equal?(false)
                log.warn('action=cleanup_orphans status=skipped reason=invalid_dry_run')
                return { success: false, error: :invalid_dry_run }
              end

              owner = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.source_owner(request_identity: request_identity, require_principal: true)
              unless owner
                log.warn('action=cleanup_orphans status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              principal_id = owner[:identity_principal_id]
              detection = orphan_report(path: path, principal_id: principal_id, strict: !dry_run)
              log.debug { "action=cleanup_orphans candidates=#{detection[:orphan_count]} preview=#{dry_run}" }
              return detection.merge(archived: 0, files_cleaned: 0, dry_run: dry_run) if detection[:orphan_count].zero?
              return detection.merge(archived: detection[:orphan_count], files_cleaned: detection[:orphan_files].size, dry_run: true) if dry_run

              files = confirmed_orphans(path: path, principal_id: principal_id, candidates: detection[:orphan_files])
              unless files
                log.warn('action=cleanup_orphans status=skipped reason=scope_changed')
                return { success: false, archived: 0, error: :scope_changed }
              end

              if files.empty?
                log.debug('action=cleanup_orphans status=skipped reason=none_confirmed')
                return { success: true, archived: 0, files_cleaned: 0, dry_run: false }
              end

              archive_orphans(path: path, principal_id: principal_id, files: files)
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: 'knowledge.maintenance.manifest')
              { success: false, error: :invalid_manifest }
            rescue IOError, SystemCallError, EncodingError, Sequel::Error => e
              handle_exception(e, level: :warn, operation: 'knowledge.maintenance.cleanup_orphans', path: path)
              { success: false, error: e.message }
            end
          end

          def archive_orphans(path:, principal_id:, files:, **)
            receipts = Legion::Extensions::Knowledge::Helpers::CorpusReceipts.new(principal_id: principal_id)
            protected_ids = receipts.retained_ids(root: ::File.expand_path(path))
            unless protected_ids
              log.warn('action=cleanup_orphans status=skipped reason=incomplete_manifest')
              return { success: false, archived: 0, error: :incomplete_manifest }
            end

            archived = archive_orphan_entries(files: files, principal_id: principal_id, protected_ids: protected_ids)
            log.info { "action=cleanup_orphans status=completed archived=#{archived} protected=#{protected_ids.size}" }
            { success: true, archived: archived, files_cleaned: archived.positive? ? files.size : 0, dry_run: false }
          end
          private_class_method :archive_orphans

          def reindex(path:, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              # Let the scan commit checkpoints only after each file succeeds.
              log.debug('action=reindex status=started')
              outcome = Legion::Extensions::Knowledge::Runners::Ingest.ingest_corpus(path: path, force: true, request_identity: request_identity)
              log.info { "action=reindex success=#{outcome[:success]}" }
              outcome
            rescue IOError, SystemCallError, Sequel::Error => e
              handle_exception(e, level: :warn, operation: 'knowledge.maintenance.reindex', path: path)
              { success: false, error: e.message }
            end
          end

          def health(path: nil, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              unless settings[:enabled] == true
                log.debug('action=health status=skipped reason=disabled')
                return { success: false, error: :disabled }
              end

              owner = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.source_owner(request_identity: request_identity)
              unless owner
                log.warn('action=health status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              resolved = path.nil? ? settings[:corpus_path] : path
              if resolved.nil? || resolved.to_s.empty?
                log.warn('action=health status=skipped reason=path_required')
                return { success: false, error: 'corpus_path is required' }
              end

              resolved = ::File.expand_path(resolved)
              principal_id = owner[:identity_principal_id]
              scan_entries = Legion::Extensions::Knowledge::Helpers::Manifest.scan(path: resolved)
              store_path = Legion::Extensions::Knowledge::Helpers::ManifestStore.store_path(corpus_path: resolved, principal_id: principal_id)
              manifest_file = ::File.exist?(store_path)
              last_ingest   = manifest_file ? ::File.mtime(store_path).iso8601 : nil

              rows = corpus_activity(path: resolved, principal_id: principal_id)
              sources = rows.map { |row| row[:source_file] }.uniq
              manifest_paths = load_manifest_files(path: resolved, principal_id: principal_id)
              log.debug { "action=health files=#{scan_entries.size} tracked=#{manifest_paths.size} indexed=#{sources.size} chunks=#{rows.size}" }
              {
                success: true,
                local:   build_local_stats(resolved, scan_entries, manifest_file, last_ingest),
                apollo:  apollo_stats_from_rows(rows: rows, files: sources.size),
                sync:    { orphan_count: (sources - manifest_paths).size, missing_count: (scan_entries.map { |e| e[:path] } - sources).size }
              }
            rescue IOError, SystemCallError, Sequel::Error => e
              handle_exception(e, level: :warn, operation: 'knowledge.maintenance.health', path: path)
              { success: false, error: e.message }
            end
          end

          def quality_report(limit: nil, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              unless settings[:enabled] == true
                log.debug('action=quality_report status=skipped reason=disabled')
                return { success: false, error: :disabled }
              end

              owner = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.content_owner(request_identity: request_identity)
              unless owner
                log.warn('action=quality_report status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              principal_id = owner[:identity_principal_id]
              unless principal_id && Legion::Data.connected?
                log.debug('action=quality_report status=skipped reason=storage_unavailable')
                return { success: true, hot_chunks: [], cold_chunks: [], low_confidence: [], poor_retrieval: [],
                         summary: { total_queries: 0, avg_retrieval_score: nil, chunks_never_accessed: 0, chunks_below_threshold: 0 } }
              end

              quality_for_principal(principal_id: principal_id, limit: limit)
            rescue IOError, SystemCallError, Sequel::Error => e
              handle_exception(e, level: :warn, operation: 'knowledge.maintenance.quality_report')
              { success: false, error: e.message }
            end
          end

          def quality_for_principal(principal_id:, limit:, **)
            limit = settings[:maintenance][:quality_report_limit] if limit.nil?
            threshold = settings[:maintenance][:stale_threshold]
            cutoff = Time.now - (settings[:maintenance][:cold_chunk_days] * 86_400)
            context = Sequel.pg_jsonb_op(:source_context)
            file = context.get_text('source_file').as(:source_file)
            chunks = Legion::Data::Model::Apollo::Entry.where(access_scope: 'private', identity_principal_id: principal_id,
                                                              source_agent: 'lex-knowledge', source_channel: 'corpus_ingest')
                                                       .exclude(status: 'archived').exclude(context.get_text('chunk_index') => nil)
            hot = chunks.where(access_count: 1..).order(Sequel.desc(:access_count)).limit(limit)
                        .select(:id, :access_count, :confidence, file).map(&:values)
            cold = chunks.where(access_count: 0).where { created_at < cutoff }.order(:created_at).limit(limit)
                         .select(:id, :confidence, :created_at, file).map { |row| row.values.merge(created_at: row[:created_at]&.iso8601) }
            stale = chunks.where { confidence < threshold }
            low = stale.order(:confidence).limit(limit).select(:id, :confidence, :access_count, file).map(&:values)
            # Apollo records the queried entry even when the log has no caller ID.
            queries = Legion::Data::Model::Apollo::AccessLog.where(action: 'query', entry_id: chunks.select(:id)).count

            log.debug { "action=quality_report hot=#{hot.size} cold=#{cold.size} low_confidence=#{low.size} queries=#{queries}" }
            {
              success:        true,
              hot_chunks:     hot,
              cold_chunks:    cold,
              low_confidence: low,
              poor_retrieval: [],
              summary:        { total_queries: queries, avg_retrieval_score: nil, chunks_never_accessed: chunks.where(access_count: 0).count,
                                chunks_below_threshold: stale.count }
            }
          end
          private_class_method :quality_for_principal

          def build_local_stats(path, scan_entries, manifest_file, last_ingest)
            {
              corpus_path:     path,
              file_count:      scan_entries.size,
              total_bytes:     scan_entries.sum { |e| e[:size] },
              manifest_exists: manifest_file,
              last_ingest:     last_ingest
            }
          end
          private_class_method :build_local_stats

          def corpus_activity(path:, principal_id:)
            return [] unless principal_id && Legion::Data.connected?

            context = Sequel.pg_jsonb_op(:source_context)
            columns = [:confidence, :status, :access_count, :created_at, context.get_text('source_file').as(:source_file),
                       Sequel.case({ { embedding: nil } => 0 }, 1).as(:embedded)]
            Legion::Data::Model::Apollo::Entry.where(access_scope: 'private', identity_principal_id: principal_id,
                                                     source_agent: 'lex-knowledge', source_channel: 'corpus_ingest')
                                              .exclude(status: 'archived').exclude(context.get_text('chunk_index') => nil)
                                              .select(*columns).all.select { |row| in_corpus?(path: path, file: row[:source_file]) }
          end
          private_class_method :corpus_activity

          def apollo_stats_from_rows(rows:, files:)
            return apollo_defaults if rows.empty?

            total = rows.size
            confidences     = rows.map { |r| r[:confidence].to_f }
            with_embeddings = rows.sum { |r| r[:embedded] }
            stale_threshold = settings[:maintenance][:stale_threshold]
            timestamps      = rows.map { |r| r[:created_at] }

            {
              total_chunks:        total,
              by_status:           rows.map { |row| row[:status].to_sym }.tally,
              embedding_coverage:  (with_embeddings.to_f / total).round(4),
              avg_confidence:      confidences.sum / confidences.size.to_f,
              confidence_range:    confidences.minmax,
              stale_count:         confidences.count { |c| c < stale_threshold },
              never_accessed:      rows.count { |r| r[:access_count].to_i.zero? },
              unique_source_files: files,
              oldest_chunk:        timestamps.min&.iso8601,
              newest_chunk:        timestamps.max&.iso8601
            }
          end
          private_class_method :apollo_stats_from_rows

          def apollo_defaults
            {
              total_chunks:        0,
              by_status:           {},
              embedding_coverage:  0.0,
              avg_confidence:      0.0,
              confidence_range:    [0.0, 0.0],
              stale_count:         0,
              never_accessed:      0,
              unique_source_files: 0,
              oldest_chunk:        nil,
              newest_chunk:        nil
            }
          end
          private_class_method :apollo_defaults

          def orphan_report(path:, principal_id:, strict: false)
            manifest_files = load_manifest_files(path: path, principal_id: principal_id, strict: strict)
            apollo_files = load_apollo_source_files(path: path, principal_id: principal_id).select { |file| in_corpus?(path: path, file: file) }
            orphan_files = apollo_files.uniq - manifest_files
            {
              success:              true,
              orphan_count:         orphan_files.size,
              orphan_files:         orphan_files,
              total_apollo_chunks:  apollo_files.size,
              total_manifest_files: manifest_files.size
            }
          end
          private_class_method :orphan_report

          def load_manifest_files(path:, principal_id:, strict: false)
            manifest = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(corpus_path: path, principal_id: principal_id, strict: strict)
            manifest.filter_map { |entry| ::File.expand_path(entry[:path]) if entry[:path] }.uniq
          end
          private_class_method :load_manifest_files

          def load_apollo_source_files(path:, principal_id:)
            return [] unless principal_id && Legion::Data.connected?

            context = Sequel.pg_jsonb_op(:source_context)
            Legion::Data::Model::Apollo::Entry.where(access_scope: 'private', identity_principal_id: principal_id,
                                                     source_agent: 'lex-knowledge', source_channel: 'corpus_ingest')
                                              .exclude(status: 'archived').exclude(context.get_text('chunk_index') => nil)
                                              .select_map(context.get_text('source_file')).select { |file| in_corpus?(path: path, file: file) }
          end
          private_class_method :load_apollo_source_files

          def in_corpus?(path:, file:)
            return false unless file.is_a?(String) && !file.include?("\0") && ::File.absolute_path?(file) && ::File.expand_path(file) == file

            file.start_with?(::File.join(::File.expand_path(path), ''))
          end
          private_class_method :in_corpus?

          def confirmed_orphans(path:, principal_id:, candidates:)
            root = ::File.expand_path(path)
            key = Legion::Extensions::Knowledge::Helpers::Manifest.root_key(path: root)
            checkpoint = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(corpus_path: root, principal_id: principal_id, strict: true)
            return unless checkpoint.all? { |entry| entry[:root_key] == key }

            retained = checkpoint.to_set { |entry| entry[:path] }
            siblings = Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors.map { |monitor| monitor[:path] } - [root]
            files = candidates.select do |file|
              next false if retained.include?(file) || siblings.any? { |other| in_corpus?(path: other, file: file) }

              Legion::Extensions::Knowledge::Helpers::Manifest.removed?(root: root, file: file, expected_root: key)
            end
            return unless settings[:enabled] == true && Legion::Extensions::Knowledge::Helpers::CorpusIdentity.current[:identity_principal_id] == principal_id

            files
          end
          private_class_method :confirmed_orphans

          def archive_orphan_entries(files:, principal_id:, protected_ids:)
            context = Sequel.pg_jsonb_op(:source_context)
            entries = Legion::Data::Model::Apollo::Entry.where(access_scope: 'private', identity_principal_id: principal_id,
                                                               source_agent: 'lex-knowledge', source_channel: 'corpus_ingest')
                                                        .exclude(status: 'archived').exclude(context.get_text('chunk_index') => nil)
                                                        .where(context.get_text('source_file') => files)
            candidates = entries.select_map(:id).reject { |id| protected_ids.include?(id) }
            return 0 if candidates.empty?

            entries.where(id: candidates).update(status: 'archived', updated_at: Time.now)
          end
          private_class_method :archive_orphan_entries
        end
      end
    end
  end
end
