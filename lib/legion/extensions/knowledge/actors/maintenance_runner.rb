# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      module Actor
        class MaintenanceRunner < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def runner_class(**)    = Legion::Extensions::Knowledge::Runners::Maintenance
          def function(**)        = 'health'
          def check_subtask?(**)  = false
          def generate_task?(**)  = false

          # Every can already be running when the monitor list becomes empty.
          def runner(**)
            unless enabled?
              log.debug('action=maintenance_runner status=idle')
              return
            end

            log.debug('action=maintenance_runner status=dispatching')
            super()
          end

          def time(**)
            actors = settings[:actors]
            raise ArgumentError, 'knowledge.actors must be a hash' unless actors.is_a?(Hash)

            seconds = actors[:maintenance_interval]
            return seconds if (seconds.is_a?(Integer) || seconds.is_a?(Float)) && seconds.positive? && seconds.to_f.finite?

            raise ArgumentError, 'knowledge.actors.maintenance_interval must be a finite positive number of seconds'
          end

          def enabled?(**) # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            settings[:enabled] == true && Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors.any?
          rescue IOError, SystemCallError => e
            handle_exception(e, level: :warn, operation: 'knowledge.maintenance_runner.enabled')
            false
          end

          def args(**)
            path = settings[:corpus_path]
            return { path: ::File.expand_path(path) } unless path.to_s.strip.empty?

            { path: Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors.first&.fetch(:path) }
          end
        end
      end
    end
  end
end
