# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'tempfile'
require 'legion/json'
require 'legion/extensions/knowledge/helpers/corpus_identity'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module ManifestStore
          extend Legion::Logging::Helper
          extend Legion::JSON::Helper
          extend Legion::Settings::Helper

          module_function

          def load(corpus_path:, strict: false, first_scan: false, **scope)
            path = store_path(corpus_path: corpus_path, **scope)
            return [] unless (strict && !first_scan) || ::File.exist?(path) || ::File.symlink?(path)
            raise IOError, 'unsafe corpus manifest' unless ::File.lstat(path).file?

            raw = ::File.open(path, ::File::RDONLY | ::File::NOFOLLOW | ::File::NONBLOCK, encoding: 'utf-8', &:read)
            entries = json_load(raw)
            raise IOError, 'invalid corpus manifest' unless entries.is_a?(Array) && entries.all? { |row| row.is_a?(Hash) && row[:path].is_a?(String) }
            raise IOError, 'invalid corpus checkpoint' if strict && !valid_entries?(entries: entries, root: corpus_path)

            entries
          rescue Legion::JSON::ParseError => e
            failure = e.class.new('Invalid corpus manifest').tap { |error| error.set_backtrace(e.backtrace) }
            raise failure, cause: nil if strict

            handle_exception(failure, level: :warn, operation: 'knowledge.manifest_store.parse')
            []
          rescue IOError, SystemCallError, EncodingError => e
            raise if strict

            handle_exception(e, level: :warn, operation: 'knowledge.manifest_store.load', corpus_path: corpus_path)
            []
          end

          def save(corpus_path:, manifest:, expected: nil, **scope)
            with_log_context(__method__) do
              path = store_path(corpus_path: corpus_path, **scope)
              directory = ::File.dirname(path)
              ::FileUtils.mkdir_p(directory, mode: 0o700)
              status = ::File.open(directory, ::File::RDONLY | ::File::NOFOLLOW) do |folder|
                next :lock_failed unless folder.flock(::File::LOCK_EX)
                next :conflict if expected && expected != load(corpus_path: corpus_path, strict: true, first_scan: true, **scope)

                ::Tempfile.create('.manifest-', directory, mode: ::File::NOFOLLOW) do |temporary|
                  temporary.write(json_dump(manifest.map { |e| serialize_entry(e) }))
                  temporary.fsync
                  ::File.rename(temporary.path, path)
                  folder.fsync
                end
                :saved
              end
              unless status == :saved
                log.warn { "action=checkpoint status=failed reason=#{status}" }
                return false
              end

              log.info { "action=checkpoint status=saved files=#{manifest.size}" }
              true
            rescue IOError, SystemCallError, EncodingError, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: 'knowledge.manifest_store.save', corpus_path: corpus_path)
              false
            end
          end

          def store_path(corpus_path:, principal_id: Legion::Extensions::Knowledge::Helpers::CorpusIdentity.current[:identity_principal_id], **)
            # A legacy path-only manifest says nothing about private ingestion.
            hash = manifest_id(corpus_path: corpus_path, principal_id: principal_id)
            ::File.join(::File.expand_path(settings[:manifest_directory]), "#{hash}.manifest.json")
          end

          def manifest_id(corpus_path:, principal_id:, **)
            ::Digest::SHA256.hexdigest(json_dump([principal_id, ::File.expand_path(corpus_path.to_s)]))[0, 16]
          end

          def valid_id?(value:, **)
            return value.positive? if value.is_a?(Integer)

            value.is_a?(String) && value.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i) && value.delete('-').match?(/[1-9a-f]/i)
          end

          def serialize_entry(entry)
            entry.merge(mtime: entry[:mtime].to_s)
          end
          private_class_method :serialize_entry

          def valid_entries?(entries:, root:)
            prefix = ::File.join(::File.expand_path(root), '')
            return false unless entries.uniq { |entry| entry[:path] }.size == entries.size

            entries.all? do |entry|
              file = entry[:path]
              file.start_with?(prefix) && !file.include?("\0") && ::File.expand_path(file) == file &&
                entry[:sha256].is_a?(String) && entry[:sha256].match?(/\A[0-9a-f]{64}\z/) &&
                entry[:size].is_a?(Integer) && entry[:size] >= 0 && valid_receipt?(entry: entry)
            end
          end
          private_class_method :valid_entries?

          def valid_receipt?(entry:)
            return true unless entry.key?(:occurrences) || entry.key?(:expected) || entry.key?(:filtered)

            rows = entry[:occurrences]
            return false unless rows.is_a?(Array) && entry[:filtered].is_a?(Integer) && entry[:filtered] >= 0
            return false unless entry[:expected] == rows.size + entry[:filtered]

            rows.all? do |row|
              row.is_a?(Hash) && row.size == 4 && valid_id?(value: row[:entry_id]) && row[:content_hash].is_a?(String) &&
                row.values_at(:section_index, :chunk_index).all? { |index| index.is_a?(Integer) && index >= 0 }
            end
          end
          private_class_method :valid_receipt?
        end
      end
    end
  end
end
