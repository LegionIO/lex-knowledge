# frozen_string_literal: true

require 'legion/extensions/knowledge/helpers/corpus_identity'

module Legion
  module Extensions
    module Knowledge
      module Runners
        module Corpus
          include Legion::Extensions::Helpers::Lex
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          module_function

          def manifest_path(path:, request_identity: PROCESS_CALL, **)
            owner = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.source_owner(request_identity: request_identity)
            return unless owner

            Legion::Extensions::Knowledge::Helpers::ManifestStore.store_path(corpus_path: path, principal_id: owner[:identity_principal_id])
          end

          def corpus_stats(path:, extensions: nil, request_identity: PROCESS_CALL, **)
            return { success: false, error: :disabled } unless settings[:enabled] == true

            authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
            return { success: false, error: 'identity_required' } unless authorized

            return { success: false, error: 'path does not exist' } unless ::File.exist?(path)

            opts = { path: path }
            opts[:extensions] = extensions if extensions
            entries = Legion::Extensions::Knowledge::Helpers::Manifest.scan(**opts)
            chunk_count = entries.sum do |entry|
              sections = Legion::Extensions::Knowledge::Helpers::Parser.parse(file_path: entry[:path])
              next 0 if sections.first&.key?(:error)

              Legion::Extensions::Knowledge::Helpers::Chunker.chunk(sections: sections).size
            end

            {
              success:          true,
              path:             path,
              file_count:       entries.size,
              estimated_chunks: chunk_count,
              total_bytes:      entries.sum { |e| e[:size] }
            }
          rescue IOError, SystemCallError, EncodingError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus.corpus_stats', path: path)
            { success: false, error: e.message }
          end
        end
      end
    end
  end
end
