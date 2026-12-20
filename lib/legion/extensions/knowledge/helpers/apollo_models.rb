# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module ApolloModels
          class << self
            # A standalone client has no host process identity. A name or a
            # request parameter cannot establish ownership of a local directory.
            def corpus_identity(**)
              return {} unless defined?(Legion::Identity::Process)

              process = Legion::Identity::Process.identity_hash
              principal = process[:db_principal_id]
              return {} unless principal.is_a?(Integer) && principal.positive?

              { access_scope: 'private', identity_principal_id: principal, identity_id: process[:db_identity_id],
                identity_canonical_name: process[:canonical_name] }.freeze
            end

            def entry(principal_id: corpus_identity[:identity_principal_id], **)
              return unless principal_id

              model = namespaced_apollo_model(:Entry) || legacy_model(:ApolloEntry)
              model&.where(access_scope: 'private', identity_principal_id: principal_id)
            end

            def access_log
              namespaced_apollo_model(:AccessLog) || legacy_model(:ApolloAccessLog)
            end

            def entry_available?
              !entry.nil?
            end

            def access_log_available?
              !access_log.nil?
            end

            private

            def namespaced_apollo_model(name)
              return nil unless defined?(Legion::Data::Model::Apollo)
              return nil unless Legion::Data::Model::Apollo.const_defined?(name, false)

              Legion::Data::Model::Apollo.const_get(name, false)
            end

            def legacy_model(name)
              return nil unless defined?(Legion::Data::Model)
              return nil unless Legion::Data::Model.const_defined?(name, false)

              Legion::Data::Model.const_get(name, false)
            end
          end
        end
      end
    end
  end
end
