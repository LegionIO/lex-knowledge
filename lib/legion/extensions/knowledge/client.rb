# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      class Client
        include Legion::Extensions::Knowledge::Runners::Ingest
        include Legion::Extensions::Knowledge::Runners::Query
        include Legion::Extensions::Knowledge::Runners::Corpus
        include Legion::Extensions::Knowledge::Runners::Maintenance
        include Legion::Extensions::Knowledge::Runners::Monitor
      end
    end
  end
end
