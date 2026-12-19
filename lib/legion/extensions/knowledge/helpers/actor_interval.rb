# frozen_string_literal: true

require 'legion/extensions/knowledge/settings'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module ActorInterval
          private

          def actor_interval(key:, **)
            configured = settings
            raise ArgumentError, 'knowledge settings must be a hash' unless configured.is_a?(Hash)

            defaults = Legion::Extensions::Knowledge.default_settings[:actors]
            actors = configured.fetch(:actors, defaults)
            raise ArgumentError, 'knowledge.actors must be a hash' unless actors.is_a?(Hash)

            # Only a missing key inherits the default. Invalid values must
            # reach the job engine before it schedules a timer.
            seconds = actors.fetch(key) { defaults.fetch(key) }
            return seconds if (seconds.is_a?(Integer) || seconds.is_a?(Float)) && seconds.positive? && seconds.to_f.finite?

            raise ArgumentError, "knowledge.actors.#{key} must be a finite positive number of seconds"
          end
        end
      end
    end
  end
end
