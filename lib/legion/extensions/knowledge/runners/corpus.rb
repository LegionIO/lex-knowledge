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

          def manifest_path(path:, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              owner = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.source_owner(request_identity: request_identity)
              unless owner
                log.warn('action=manifest_path status=skipped reason=identity_required')
                return
              end

              log.debug('action=manifest_path status=resolving')
              Legion::Extensions::Knowledge::Helpers::ManifestStore.store_path(corpus_path: path, principal_id: owner[:identity_principal_id])
            end
          end

          def corpus_stats(path:, extensions: nil, request_identity: Legion::Extensions::Knowledge::PROCESS_CALL, **)
            with_log_context(__method__) do
              unless settings[:enabled] == true
                log.debug('action=corpus_stats status=skipped reason=disabled')
                return { success: false, error: :disabled }
              end

              authorized = Legion::Extensions::Knowledge::Helpers::CorpusIdentity.process_owner?(request_identity: request_identity)
              unless authorized
                log.warn('action=corpus_stats status=skipped reason=identity_required')
                return { success: false, error: 'identity_required' }
              end

              unless ::File.exist?(path)
                log.warn('action=corpus_stats status=skipped reason=missing_path')
                return { success: false, error: 'path does not exist' }
              end

              opts = { path: path }
              opts[:extensions] = extensions if extensions
              entries = Legion::Extensions::Knowledge::Helpers::Manifest.scan(**opts)
              chunk_count = entries.sum do |entry|
                sections = Legion::Extensions::Knowledge::Helpers::Parser.parse(file_path: entry[:path])
                next 0 if sections.first&.key?(:error)

                Legion::Extensions::Knowledge::Helpers::Chunker.chunk(sections: sections).size
              end

              log.debug { "action=corpus_stats status=completed files=#{entries.size} estimated_chunks=#{chunk_count}" }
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
end
