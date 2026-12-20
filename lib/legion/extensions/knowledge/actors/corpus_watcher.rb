# frozen_string_literal: true

require 'legion/extensions/knowledge/helpers/actor_interval'

module Legion
  module Extensions
    module Knowledge
      module Actor
        class CorpusWatcher < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::Knowledge::Helpers::ActorInterval

          def runner_class    = 'Legion::Extensions::Knowledge::Runners::Ingest'
          def function        = 'ingest_corpus'
          def check_subtask?  = false
          def generate_task?  = false

          # Every can already be running when the monitor list becomes empty.
          def runner(**)
            super() if enabled?
          end

          def time(**)
            actor_interval(key: :watcher_interval)
          end

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            resolve_monitors.any?
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus_watcher.enabled')
            false
          end

          def args
            { monitors: resolve_monitors }
          end

          private

          def resolve_monitors
            Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus_watcher.resolve_monitors')
            []
          end
        end
      end
    end
  end
end
