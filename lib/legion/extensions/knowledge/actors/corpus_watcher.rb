# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      module Actor
        class CorpusWatcher < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def runner_class(**)    = Legion::Extensions::Knowledge::Runners::Ingest
          def function(**)        = 'ingest_corpus'
          def check_subtask?(**)  = false
          def generate_task?(**)  = false

          # Every can already be running when the monitor list becomes empty.
          def runner(**)
            return if Legion::Settings[:client][:shutting_down]
            # LegionIO owns this API; Knowledge also runs without the host.
            return if Legion::Extensions.respond_to?(:dispatch_allowed?) && !Legion::Extensions.dispatch_allowed?('lex-knowledge')

            unless enabled?
              log.debug('action=corpus_watcher status=idle')
              return
            end

            log.debug('action=corpus_watcher status=dispatching')
            begin
              with_log_context(function) do
                Legion::Runner.run(runner_class: runner_class, function: function, args: args,
                                   check_subtask: check_subtask?, generate_task: generate_task?)
              end
            rescue IOError, SystemCallError => e
              handle_exception(e, level: :warn, operation: 'knowledge.corpus_watcher.runner')
            end
          end

          def time(**)
            actors = settings[:actors]
            raise ArgumentError, 'knowledge.actors must be a hash' unless actors.is_a?(Hash)

            seconds = actors[:watcher_interval]
            return seconds if (seconds.is_a?(Integer) || seconds.is_a?(Float)) && seconds.positive? && seconds.to_f.finite?

            raise ArgumentError, 'knowledge.actors.watcher_interval must be a finite positive number of seconds'
          end

          def enabled?(**) # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            settings[:enabled] == true && Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors.any?
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: 'knowledge.corpus_watcher.enabled')
            false
          end

          def args(**)
            { monitors: Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors, scheduled: true }
          end
        end
      end
    end
  end
end
