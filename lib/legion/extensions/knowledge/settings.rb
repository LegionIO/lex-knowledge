# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      def self.default_settings(**)
        {
          corpus_path:     nil,
          monitors:        [],
          local_reference: {
            max_cues:      8,
            max_cue_bytes: 120,
            max_passages:  24,
            excerpt_bytes: 480,
            overlap_bytes: 128
          },
          chunker:         {
            max_tokens:     512,
            overlap_tokens: 128
          },
          query:           {
            top_k:           5,
            neighbor_radius: 1
          },
          ingest:          {
            filter_prompt:    nil,
            filter_threshold: 0.5
          },
          maintenance:     {
            stale_threshold:      0.3,
            cold_chunk_days:      7,
            quality_report_limit: 10
          },
          actors:          {
            watcher_interval:     300,
            maintenance_interval: 21_600
          }
        }
      end
    end
  end
end
