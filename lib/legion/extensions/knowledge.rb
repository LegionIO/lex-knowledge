# frozen_string_literal: true

require 'legion/logging'
require 'legion/settings'
require 'legion/json'
require 'legion/extensions/knowledge/settings'
require_relative 'knowledge/version'
require_relative 'knowledge/helpers/manifest'
require_relative 'knowledge/helpers/manifest_store'
require_relative 'knowledge/helpers/parser'
require 'legion/extensions/knowledge/helpers/local_reference'
require_relative 'knowledge/helpers/chunker'
require_relative 'knowledge/helpers/apollo_models'
require_relative 'knowledge/runners/ingest'
require_relative 'knowledge/runners/query'
require_relative 'knowledge/runners/corpus'
require_relative 'knowledge/runners/maintenance'
require_relative 'knowledge/runners/monitor'
require_relative 'knowledge/client'

if Legion.const_defined?(:Transport, false)
  require_relative 'knowledge/transport/exchanges/knowledge'
  require_relative 'knowledge/transport/queues/ingest'
  require_relative 'knowledge/transport/messages/ingest_message'
  require_relative 'knowledge/transport/messages/monitor_reload'
end

require_relative 'knowledge/actors/corpus_watcher'
require_relative 'knowledge/actors/maintenance_runner'

require_relative 'knowledge/actors/corpus_ingest'

module Legion
  module Extensions
    module Knowledge
      extend Legion::Logging::Helper
      extend Legion::Settings::Helper
      extend Legion::Extensions::Core if defined?(Legion::Extensions::Core)

      def self.remote_invocable?
        false
      end
    end
  end
end
