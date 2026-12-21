# frozen_string_literal: true

require 'digest'
require 'fileutils'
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

          def load(corpus_path:, strict: false, **scope)
            path = store_path(corpus_path: corpus_path, **scope)
            return [] unless strict || ::File.exist?(path)

            raw = ::File.read(path, encoding: 'utf-8')
            entries = json_load(raw)
            raise IOError, 'invalid corpus manifest' unless entries.is_a?(Array) && entries.all? { |row| row.is_a?(Hash) && row[:path].is_a?(String) }

            entries
          rescue IOError, SystemCallError, EncodingError, Legion::JSON::ParseError => e
            raise if strict

            handle_exception(e, level: :warn, operation: 'knowledge.manifest_store.load', corpus_path: corpus_path)
            []
          end

          def save(corpus_path:, manifest:, **scope)
            path = store_path(corpus_path: corpus_path, **scope)
            ::FileUtils.mkdir_p(::File.dirname(path))
            tmp = "#{path}.tmp"
            ::File.write(tmp, json_dump(manifest.map { |e| serialize_entry(e) }))
            ::File.rename(tmp, path)
            true
          rescue IOError, SystemCallError, EncodingError => e
            handle_exception(e, level: :warn, operation: 'knowledge.manifest_store.save', corpus_path: corpus_path)
            false
          end

          def store_path(corpus_path:, principal_id: Legion::Extensions::Knowledge::Helpers::CorpusIdentity.current[:identity_principal_id], **)
            # A legacy path-only manifest says nothing about private ingestion.
            hash = ::Digest::SHA256.hexdigest(json_dump([principal_id, ::File.expand_path(corpus_path.to_s)]))[0, 16]
            ::File.join(::File.expand_path(settings[:manifest_directory]), "#{hash}.manifest.json")
          end

          def serialize_entry(entry)
            entry.merge(mtime: entry[:mtime].to_s)
          end
          private_class_method :serialize_entry
        end
      end
    end
  end
end
