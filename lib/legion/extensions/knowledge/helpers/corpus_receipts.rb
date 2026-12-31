# frozen_string_literal: true

require 'digest/sha2'
require 'pathname'
require 'legion/json'
require 'legion/logging/helper'
require 'legion/settings/helper'
require 'legion/extensions/knowledge/helpers/manifest_store'
require 'sequel/extensions/pg_json_ops'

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
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          # Shared with Executive::GoalManagement::Helpers::SourceEvidence.
          MAX_LABEL_BYTES = 255
          DIGEST = /\A[0-9a-f]{64}\z/

          def self.remote_invocable?(**)
            false
          end

          def self.label?(value:, **)
            value.is_a?(String) && value.valid_encoding? && value.bytesize.between?(1, MAX_LABEL_BYTES) &&
              !value.strip.empty? && !%w[. ..].include?(value) && !value.match?(%r{[[:cntrl:]/\\]})
          end

          def self.labels?(values:, **)
            values.is_a?(Array) && values.size.between?(1, source_label_limit) && values.all? { |value| label?(value: value) }
          end

          def self.source_label_limit(**)
            limit = settings[:query][:source_label_limit]
            return limit if limit.is_a?(Integer) && limit.between?(1, Legion::Extensions::Knowledge::MAX_SOURCE_LABELS)

            raise ArgumentError, 'query.source_label_limit must be a positive integer within the source limit'
          end

          def self.source_entry_limit(**)
            limit = settings[:query][:source_entry_limit]
            return limit if limit.is_a?(Integer) && limit.between?(1, Legion::Extensions::Knowledge::MAX_SOURCE_ENTRIES)

            raise ArgumentError, 'query.source_entry_limit must be a positive integer within the source limit'
          end

          def self.private_entries(principal_id:, **)
            Legion::Data::Model::Apollo::Entry.where(access_scope: 'private', identity_principal_id: principal_id, is_latest: true,
                                                     source_agent: 'lex-knowledge', source_channel: 'corpus_ingest')
                                              .exclude(status: 'archived').where(Sequel.|({ expires_at: nil }, Sequel[:expires_at] > ::Time.now))
          end

          # A host rechecking a saved citation must supply the authenticated
          # request again. There is no implicit process grant for replay.
          def self.current_sources?(sources:, request_identity: nil, spans: nil, **)
            return false unless settings[:enabled] == true && Legion::Data.connected?

            limit = source_label_limit
            return false unless valid_batch?(rows: sources, limit: limit)
            return false unless sources.all? { |source| valid_source?(source: source) }
            return false unless spans.nil? || valid_batch?(rows: spans, limit: limit)

            rows = verified_sources(sources: sources, request_identity: request_identity)
            return false unless rows
            return true if spans.nil?

            excerpts = spans.map { |span| verified_excerpt(rows: rows, span: span) }
            return false if excerpts.any?(&:nil?)

            yield excerpts if block_given?
            true
          end

          def self.valid_batch?(rows:, limit:)
            rows.is_a?(Array) && rows.size.between?(1, limit)
          end
          private_class_method :valid_batch?

          def self.digest?(value:)
            value.is_a?(String) && value.ascii_only? && value.match?(DIGEST)
          end
          private_class_method :digest?

          def self.verified_sources(sources:, request_identity:)
            principal = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.for_request(request_identity: request_identity)
            return unless principal && Legion::Data::Models.loaded_models&.include?('apollo/entries')
            return unless Legion::Data::Model::Apollo::Entry.db.equal?(Legion::Data.connection)

            ids = sources.map { |source| source[:id] }
            rows = private_entries(principal_id: principal).where(id: ids, status: %w[candidate confirmed])
                                                           .select(:id, :content, :source_context, :content_hash).to_hash(:id)
            receipts = new(principal_id: principal, entry_ids: ids)
            return unless (ids - receipts.matching_ids(labels: sources.map { |source| source[:source_label] })).empty?

            rows if sources.all? { |source| matches?(source: source, row: rows[source[:id]], receipts: receipts) }
          rescue IOError, SystemCallError, Sequel::Error, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus_receipts.current_sources')
            false
          end
          private_class_method :verified_sources

          def self.verified_excerpt(rows:, span:)
            return unless span.is_a?(Hash) && span.size == 4

            content = rows[span[:id]]&.[](:content)
            offset, length, digest = span.values_at(:offset, :length, :digest)
            maximum = Legion::Extensions::Knowledge::MAX_EXCERPT_CHARACTERS
            return unless content && offset.is_a?(Integer) && offset >= 0 && length.is_a?(Integer) && length.between?(1, maximum * 4)
            return unless offset + length <= content.bytesize && digest?(value: digest)

            excerpt = content.byteslice(offset, length).force_encoding(Encoding::UTF_8)
            return unless excerpt.valid_encoding? && excerpt.length <= maximum

            excerpt if ::Digest::SHA256.hexdigest(excerpt) == digest
          end
          private_class_method :verified_excerpt

          def self.valid_source?(source:)
            source.is_a?(Hash) && Legion::Extensions::Knowledge::Helpers::ManifestStore.valid_id?(value: source[:id]) &&
              label?(value: source[:source_label]) && source.values_at(:digest, :document_id, :revision).all? { |value| digest?(value: value) }
          end
          private_class_method :valid_source?

          def self.matches?(source:, row:, receipts:)
            return false unless row && row[:content].is_a?(String) && ::Digest::SHA256.hexdigest(row[:content]) == source[:digest]

            context = row[:source_context]
            context = json_load(context) if context.is_a?(String)
            context = Hash.try_convert(context)&.transform_keys(&:to_sym)
            return false unless context && context[:manifest_id]

            receipts.references(entry_id: source[:id], context: context, content_hash: row[:content_hash], content: row[:content]).any? do |ref|
              ref[:document_id] == source[:document_id] && ref[:revision] == source[:revision] &&
                ::File.basename(ref[:source_file]) == source[:source_label]
            end
          end
          private_class_method :matches?

          def self.source(principal_id:, file:, digest:, format:, root: nil, origin: 'file', **)
            manifest = Legion::Extensions::Knowledge::Helpers::ManifestStore.manifest_id(corpus_path: root, principal_id: principal_id) if root
            document = ::Digest::SHA256.hexdigest(json_dump([principal_id, manifest, file]))
            { document_id: document, revision: ::Digest::SHA256.hexdigest(json_dump([document, digest])),
              manifest_id: manifest, source_origin: origin, source_format: format }.compact
          end

          # An unmonitored root is discoverable only through its own Apollo rows.
          # Sharing its last entry with another root would hide the entire receipt.
          def self.passage_key(content:, context:, **)
            bytes = context[:isolated_manifest] ? "#{context.fetch(:manifest_id)}\0#{content}" : content
            ::Digest::SHA256.hexdigest(bytes)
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

          # Resolve exact basenames from completed owner receipts, including a
          # shared chunk first stored under a different filename.
          def matching_ids(labels:, **)
            selection(labels: labels).fetch(:entry_ids, [])
          end

          # Resolve names before deduplication or ranking. Two files can share
          # every entry ID and still be distinct documents.
          def selection(labels:, **)
            limit = Legion::Extensions::Knowledge::Helpers::CorpusReceipts.source_entry_limit
            roots = configured_roots | original_roots
            return { entry_ids: [] } if roots.size > manifest_limit

            ids = Set.new
            names = Set.new
            roots.each do |root|
              entries = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(corpus_path: root, principal_id: @principal_id, strict: true,
                                                                                   first_scan: true)
              @manifests[root] = index_entries(root: root, manifest: entries) if @entry_ids.any?
              entries.each do |entry|
                name = ::File.basename(entry[:path])
                next unless labels.include?(name) && entry[:occurrences]&.any?
                return { error: :ambiguous_source_label } unless names.add?(name)

                entry[:occurrences].each do |row|
                  ids << row[:entry_id]
                  return { entry_ids: [] } if ids.size > limit
                end
              end
            end
            { entry_ids: ids.to_a }
          end

          # Older Apollo writers can publish a partial batch as current. Count
          # unmatched recent IDs without retrieving or boosting their content.
          def unconfirmed_count(limit:, **)
            return 0 unless limit.positive?

            entries = Legion::Extensions::Knowledge::Helpers::CorpusReceipts.private_entries(principal_id: @principal_id)
            manifest = Sequel.pg_jsonb_op(:source_context).get_text('manifest_id')
            pending = entries.exclude(manifest => nil).reverse_order(:created_at, :id).limit(limit).select_map(%i[id content_hash]).to_h
            return 0 if pending.empty?

            (configured_roots | original_roots).first(manifest_limit).each do |root|
              records = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(corpus_path: root, principal_id: @principal_id, strict: true,
                                                                                   first_scan: true)
              records.each do |entry|
                Array(entry[:occurrences]).each do |row|
                  pending.delete(row[:entry_id]) if pending[row[:entry_id]].to_s.rstrip == row[:content_hash]
                end
              end
              break if pending.empty?
            end
            pending.size
          end

          def references(entry_id:, context:, content_hash:, content: nil, **)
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
            key = content_hash.to_s.rstrip
            matches = positions.select { |row| row[:content_hash] == key }
            if DIGEST.match?(key)
              return [] unless content.is_a?(String) && self.class.passage_key(content: content, context: context) == key
            else
              # Before 0.6.30, case and whitespace variants could share an ID.
              # Only the original stored occurrence has a trustworthy origin.
              return [] unless key.match?(/\A[0-9a-f]{32}\z/)

              coordinates = %i[source_file document_id revision section_index chunk_index]
              matches.select! { |row| coordinates.all? { |field| row[field] == context[field] } }
            end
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
          def retained_ids(root:, original: [], first_scan: false, **)
            roots = [root] | configured_roots | original.filter_map { |context| root_for(context: context) }
            if roots.size > manifest_limit
              log.warn('action=retained_ids status=skipped reason=manifest_limit')
              return
            end

            ids = Set.new
            roots.each do |directory|
              records = Legion::Extensions::Knowledge::Helpers::ManifestStore.load(corpus_path: directory, principal_id: @principal_id,
                                                                                   strict: true, first_scan: first_scan)
              return nil unless records.all? { |entry| entry.key?(:occurrences) }

              records.each do |entry|
                entry[:occurrences].each { |position| ids << position[:entry_id] }
              end
            end
            log.debug { "action=retained_ids roots=#{roots.size} retained=#{ids.size}" }
            ids
          end

          private

          # A single-file import can live outside the configured monitors.
          # Read only stored coordinates. A query cannot nominate a path.
          def original_roots
            entries = Legion::Extensions::Knowledge::Helpers::CorpusReceipts.private_entries(principal_id: @principal_id)
            context = Sequel.pg_jsonb_op(:source_context)
            file = context.get_text('source_file')
            manifest = context.get_text('manifest_id')
            entries.exclude(manifest => nil).group(manifest).limit(manifest_limit + 1)
                   .select_map([Sequel.function(:min, file).as(:source_file), manifest.as(:manifest_id)]).filter_map do |path, id|
              root_for(context: { source_file: path, manifest_id: id })
            end
          end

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
            index_entries(root: root, manifest: manifest)
          rescue IOError, SystemCallError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus_receipts.load')
            {}
          end

          def index_entries(root:, manifest:)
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
          end
        end
      end
    end
  end
end
