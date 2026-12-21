# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      module Actor
        class CorpusWatcher < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def runner_class    = 'Legion::Extensions::Knowledge::Runners::Ingest'
          def function        = 'ingest_corpus'
          def check_subtask?  = false
          def generate_task?  = false

          # Every can already be running when the monitor list becomes empty.
          def runner(**)
            super() if enabled?
          end

          def time(**)
            raise ArgumentError, 'knowledge.actors must be a hash' unless settings[:actors].is_a?(Hash)

            seconds = settings[:actors][:watcher_interval]
            return seconds if (seconds.is_a?(Integer) || seconds.is_a?(Float)) && seconds.positive? && seconds.to_f.finite?

            raise ArgumentError, 'knowledge.actors.watcher_interval must be a finite positive number of seconds'
          end

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            settings[:enabled] != false && resolve_monitors.any?
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus_watcher.enabled')
            false
          end

          def args
            { monitors: resolve_monitors, scheduled: true }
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
