# frozen_string_literal: true

require 'legion/extensions/knowledge/helpers/actor_interval'

module Legion
  module Extensions
    module Knowledge
      module Actor
        class MaintenanceRunner < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::Knowledge::Helpers::ActorInterval

          def runner_class    = 'Legion::Extensions::Knowledge::Runners::Maintenance'
          def function        = 'health'
          def check_subtask?  = false
          def generate_task?  = false

          # Every can already be running when the monitor list becomes empty.
          def runner(**)
            super() if enabled?
          end

          def time(**)
            actor_interval(key: :maintenance_interval)
          end

          def enabled? # rubocop:disable Legion/Extension/ActorEnabledSideEffects
            return true unless corpus_path.to_s.strip.empty?

            Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors.any?
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.maintenance_runner.enabled')
            false
          end

          def args
            path = corpus_path
            return { path: ::File.expand_path(path) } if path && !path.strip.empty?

            monitors = Legion::Extensions::Knowledge::Runners::Monitor.resolve_monitors
            monitors.any? ? { path: monitors.first[:path] } : { path: nil }
          end

          private

          def corpus_path
            settings[:corpus_path]
          rescue StandardError => e
            handle_exception(e, level: :warn, operation: 'knowledge.maintenance_runner.corpus_path')
            nil
          end
        end
      end
    end
  end
end
