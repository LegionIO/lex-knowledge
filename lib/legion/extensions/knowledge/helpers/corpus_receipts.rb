# frozen_string_literal: true

require 'digest/sha2'
require 'pathname'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/settings/helper'
require 'legion/extensions/knowledge/helpers/manifest_store'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        # One private corpus query, one consistent view of its completed
        # manifests. Occurrences contain only identifiers and coordinates.
        class CorpusReceipts
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          extend Legion::JSON::Helper

          def self.remote_invocable?(**)
            false
          end

          def self.source(principal_id:, file:, digest:, format:, root: nil, origin: 'file', **)
            manifest = Legion::Extensions::Knowledge::Helpers::ManifestStore.manifest_id(corpus_path: root, principal_id: principal_id) if root
            document = ::Digest::SHA256.hexdigest(json_dump([principal_id, manifest, file]))
            { document_id: document, revision: ::Digest::SHA256.hexdigest(json_dump([document, digest])),
              manifest_id: manifest, source_origin: origin, source_format: format }.compact
          end

          def self.checkpoint(chunks:, receipts:, **)
            return unless chunks.all? { |chunk| receipts.key?(chunk[:content_hash]) }

            positions = chunks.filter_map do |chunk|
              id = receipts[chunk[:content_hash]]
              next unless id

              chunk.slice(:section_index, :chunk_index, :content_hash).merge(entry_id: id)
            end
            { expected: chunks.size, filtered: chunks.size - positions.size, occurrences: positions }
          end

          def initialize(principal_id:, entry_ids: [], **)
            @principal_id = principal_id
            @entry_ids = entry_ids.to_set
            @manifests = {}
            @sections = {}
          end

          def references(entry_id:, context:, content_hash:, **)
            if context[:retired]
              log.debug('action=lookup_receipt status=skipped reason=retired')
              return []
            end
            return [context] unless context.key?(:manifest_id)

            root = root_for(context: context)
            unless root
              log.debug('action=lookup_receipt status=skipped reason=unknown_root')
              return []
            end

            roots = ([root] | configured_roots).first(manifest_limit)
            positions = roots.flat_map { |directory| by_entry(root: directory).fetch(entry_id, []) }
            matches = positions.select { |row| row[:content_hash] == content_hash.to_s.rstrip }
            log.debug { "action=lookup_receipt matches=#{matches.size} roots=#{roots.size}" }
            matches
          end

          def neighbors(context:, radius:, **)
            index = context[:chunk_index]
            key = context.values_at(:document_id, :revision, :section_index)
            matches = @sections.fetch(key, []).select { |row| (row[:chunk_index] - index).abs <= radius }
            log.debug { "action=receipt_neighbors matches=#{matches.size}" }
            matches
          end

          # Cleanup must have complete coverage. Never archive a chunk still
          # cited by another file in this root or a configured sibling.
          def retained_ids(root:, **)
            roots = [root] | configured_roots
            if roots.size > manifest_limit
              log.warn('action=retained_ids status=skipped reason=manifest_limit')
              return
            end

            ids = Set.new
            roots.each do |directory|
              records = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(corpus_path: directory, principal_id: @principal_id, strict: true)
              return nil unless records.all? { |entry| entry.key?(:occurrences) }

              records.each do |entry|
                entry[:occurrences].each { |position| ids << position[:entry_id] }
              end
            end
            log.debug { "action=retained_ids roots=#{roots.size} retained=#{ids.size}" }
            ids
          end

          private

          def configured_roots
            @configured_roots ||= Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors.map { |monitor| monitor.fetch(:path) }.uniq
          end

          def manifest_limit
            limit = settings[:query][:manifest_limit]
            return limit if limit.is_a?(Integer) && limit.positive?

            raise ArgumentError, 'query.manifest_limit must be a positive integer'
          end

          # Only derive a manifest filename from an owner and an ancestor
          # of the stored source. An Apollo row cannot nominate a state path.
          def root_for(context:)
            file = context[:source_file]
            return unless file.is_a?(String) && !file.include?("\0") && ::File.absolute_path?(file)

            ::Pathname.new(file).dirname.ascend do |path|
              id = Legion::Extensions::Knowledge::Helpers::ManifestStore.manifest_id(corpus_path: path.to_s, principal_id: @principal_id)
              return path.to_s if id == context[:manifest_id]
            end
            nil
          end

          def by_entry(root:)
            @manifests[root] ||= load_index(root: root)
          end

          def load_index(root:)
            manifest = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(corpus_path: root, principal_id: @principal_id, strict: true,
                                                                                  first_scan: true)
            manifest.each_with_object({}) do |entry, entries|
              next unless entry[:occurrences]&.any? { |position| @entry_ids.include?(position[:entry_id]) }

              format = ::File.extname(entry[:path]).downcase.delete_prefix('.')
              info = Legion::Extensions::Knowledge::Helpers::CorpusReceipts.source(
                principal_id: @principal_id, file: entry[:path], root: root, digest: entry[:sha256], format: format
              )
              entry[:occurrences].each do |position|
                row = info.merge(position).merge(source_file: entry[:path])
                (entries[position[:entry_id]] ||= []) << row
                key = row.values_at(:document_id, :revision, :section_index)
                (@sections[key] ||= []) << row
              end
            end
          rescue IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus_receipts.load')
            {}
          end
        end
      end
    end
  end
end
