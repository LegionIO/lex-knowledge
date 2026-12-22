# frozen_string_literal: true

require 'legion/logging'
require 'legion/settings'
require 'legion/json'
require 'legion/data'
require 'legion/transport'
require 'legion/extensions/knowledge/version'
require 'legion/extensions/knowledge/settings'
require 'legion/extensions/knowledge/helpers/manifest'
require 'legion/extensions/knowledge/helpers/manifest_store'
require 'legion/extensions/knowledge/helpers/corpus_receipts'
require 'legion/extensions/knowledge/helpers/parser'
require 'legion/extensions/knowledge/helpers/local_reference'
require 'legion/extensions/knowledge/helpers/approved_sources'
require 'legion/extensions/knowledge/helpers/chunker'
require 'legion/extensions/knowledge/helpers/corpus_identity'
require 'legion/extensions/knowledge/runners/ingest'
require 'legion/extensions/knowledge/runners/query'
require 'legion/extensions/knowledge/runners/corpus'
require 'legion/extensions/knowledge/runners/maintenance'
require 'legion/extensions/knowledge/runners/monitor'
require 'legion/extensions/knowledge/client'

require 'legion/extensions/knowledge/transport/exchanges/knowledge'
require 'legion/extensions/knowledge/transport/queues/ingest'
require 'legion/extensions/knowledge/transport/messages/ingest_message'
require 'legion/extensions/knowledge/transport/messages/monitor_reload'

require 'legion/extensions/knowledge/actors/corpus_watcher'
require 'legion/extensions/knowledge/actors/maintenance_runner'

require 'legion/extensions/knowledge/actors/corpus_ingest'

module Legion
  module Extensions
    module Knowledge
      extend Legion::Logging::Helper
      extend Legion::Settings::Helper
      extend Legion::Extensions::Core if defined?(Legion::Extensions::Core)

      def self.remote_invocable?(**)
        false
      end
    end
  end
end
