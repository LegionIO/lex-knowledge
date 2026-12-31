# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      module Actor
        class CorpusIngest < Legion::Extensions::Actors::Subscription
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def runner_class(**)    = 'Legion::Extensions::Knowledge::Runners::Ingest'
          def runner_function(**) = 'ingest_file'
          def check_subtask?(**)  = false
          def generate_task?(**)  = false
        end
      end
    end
  end
end
