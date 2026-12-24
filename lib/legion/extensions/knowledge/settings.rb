# frozen_string_literal: true

require 'legion/settings'

module Legion
  module Extensions
    module Knowledge
      # Untrusted requests cannot raise these ceilings. Each deployment can
      # lower the active limits without changing the maximum allowed values.
      LOCAL_REFERENCE_MAXIMUMS = { max_cues: 8, max_cue_bytes: 120, max_passages: 24, excerpt_bytes: 480, overlap_bytes: 128 }.freeze
      MAX_APPROVED_SOURCES = 8
      MAX_APPROVALS = 128
      MAX_APPROVED_BYTES = 256 * 1024
      MAX_SOURCE_ENTRIES = 2048
      # Executive's source receipts permit up to eight documents and its
      # quotation contract preserves at most 240 characters per excerpt.
      MAX_SOURCE_LABELS = 8
      MAX_EXCERPT_CHARACTERS = 240

      def self.default_settings(**)
        {
          enabled:               true,
          corpus_path:           nil,
          monitors:              [],
          approved_sources:      [],
          approved_source_limit: 4,
          approved_source_bytes: MAX_APPROVED_BYTES,
          manifest_directory:    '~/.legionio/knowledge',
          scan_extensions:       %w[.md .txt .docx .pdf],
          monitor_extensions:    %w[.md .txt],
          local_reference:       LOCAL_REFERENCE_MAXIMUMS.dup,
          chunker:               {
            max_tokens:      512,
            overlap_tokens:  128,
            chars_per_token: 4
          },
          query:                 {
            top_k:              5,
            neighbor_radius:    1,
            manifest_limit:     16,
            source_label_limit: MAX_SOURCE_LABELS,
            source_entry_limit: MAX_SOURCE_ENTRIES
          },
          ingest:                {
            batch_size:           32,
            embedding_dimensions: 1024,
            filter_prompt:        nil,
            filter_threshold:     0.5
          },
          maintenance:           {
            stale_threshold:      0.3,
            cold_chunk_days:      7,
            quality_report_limit: 10
          },
          actors:                {
            watcher_interval:              300,
            watcher_operations_per_second: 0,
            watcher_page_size:             0,
            watcher_entry_limit:           256,
            maintenance_interval:          21_600
          }
        }
      end
    end
  end
end

# GAIA loads the local reference matcher independently of extension discovery.
Legion::Settings.get.load_module_settings(extensions: { knowledge: Legion::Extensions::Knowledge.default_settings })
