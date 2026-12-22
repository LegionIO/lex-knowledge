# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      module Runners
        module Corpus
          include Legion::Extensions::Helpers::Lex
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          module_function

          def manifest_path(path:, **)
            Legion::Extensions::Knowledge::Helpers::ManifestStore.store_path(corpus_path: path)
          end

          def corpus_stats(path:, extensions: nil, **)
            return { success: false, error: :disabled } unless settings[:enabled] == true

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
