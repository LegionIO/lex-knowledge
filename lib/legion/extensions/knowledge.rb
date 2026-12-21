# frozen_string_literal: true

require 'legion/logging'
require 'legion/settings'
require 'legion/json'
require 'legion/extensions/knowledge/version'
require 'legion/extensions/knowledge/helpers/manifest'
require 'legion/extensions/knowledge/helpers/manifest_store'
require 'legion/extensions/knowledge/helpers/parser'
require 'legion/extensions/knowledge/helpers/local_reference'
require 'legion/extensions/knowledge/helpers/chunker'
require 'legion/extensions/knowledge/helpers/apollo_models'
require 'legion/extensions/knowledge/runners/ingest'
require 'legion/extensions/knowledge/runners/query'
require 'legion/extensions/knowledge/runners/corpus'
require 'legion/extensions/knowledge/runners/maintenance'
require 'legion/extensions/knowledge/runners/monitor'
require 'legion/extensions/knowledge/client'

if Legion.const_defined?(:Transport, false)
  require 'legion/extensions/knowledge/transport/exchanges/knowledge'
  require 'legion/extensions/knowledge/transport/queues/ingest'
  require 'legion/extensions/knowledge/transport/messages/ingest_message'
  require 'legion/extensions/knowledge/transport/messages/monitor_reload'
end

require 'legion/extensions/knowledge/actors/corpus_watcher'
require 'legion/extensions/knowledge/actors/maintenance_runner'

require 'legion/extensions/knowledge/actors/corpus_ingest'

module Legion
  module Extensions
    module Knowledge
      extend Legion::Logging::Helper
      extend Legion::Settings::Helper
      extend Legion::Extensions::Core if defined?(Legion::Extensions::Core)

      def self.remote_invocable?
        false
      end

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
            batch_size:           32,
            embedding_dimensions: 1024,
            filter_prompt:        nil,
            filter_threshold:     0.5
          },
          maintenance:     {
            stale_threshold:      0.3,
            cold_chunk_days:      7,
            quality_report_limit: 10
          },
          actors:          {
            watcher_interval:              300,
            watcher_operations_per_second: 0,
            maintenance_interval:          21_600
          }
        }
      end
    end
  end
end
