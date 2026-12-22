# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module CorpusIdentity
          extend Legion::Logging::Helper

          class << self
            # A standalone client has no host process identity. A name or a
            # request parameter cannot establish ownership of a local directory.
            def current(**)
              return {} unless defined?(Legion::Identity::Process)

              principal = Legion::Identity::Process.db_principal_id
              return {} unless principal.is_a?(Integer) && principal.positive?

              { access_scope: 'private', identity_principal_id: principal, identity_id: Legion::Identity::Process.db_identity_id,
                identity_canonical_name: Legion::Identity::Process.canonical_name }.freeze
            end

            # Only a resolved middleware object can select an HTTP caller.
            # Never turn a display name, task argument or unbound login into
            # permission to read the daemon's private corpus.
            def for_request(request_identity:, **)
              return unless defined?(Legion::Identity::Request)
              return unless request_identity.instance_of?(Legion::Identity::Request) && request_identity.frozen? && request_identity.kind == :human

              caller = request_identity.to_caller_hash[:requested_by]
              key = caller[:principal_id]
              return unless key.is_a?(String) && caller[:type] == :human
              return local_principal(request: request_identity, key: key) if key.start_with?('system:')
              return unless key.match?(/\Ahuman:[0-9a-f]{64}\z/) && %i[jwt kerberos].include?(request_identity.source)

              mapped_principal(provider: request_identity.source.to_s, key: key)
            end

            private

            def local_principal(request:, key:)
              owner = current
              name = owner[:identity_canonical_name]
              return unless name.is_a?(String) && !name.strip.empty? && !%w[default system unknown anonymous].include?(name.strip.downcase)
              return unless Legion::Identity::Process.kind == :human && request.canonical_name == name && key == "system:#{name}"

              source = Legion::Identity::Process.source || :local
              credential = Legion::Identity::Request::SOURCE_NORMALIZATION.fetch(source, source)
              owner[:identity_principal_id] if request.source == credential
            end

            def mapped_principal(provider:, key:)
              return unless defined?(Legion::Data::Model::Identity::Provider) && Legion::Data.connected?
              return unless defined?(Legion::Data::Model::Identity::Identity) && defined?(Legion::Data::Model::Identity::Principal)

              provider_id = Legion::Data::Model::Identity::Provider.where(name: provider, enabled: true, facing: %w[human both]).get(:id)
              return unless provider_id

              ids = Legion::Data::Model::Identity::Identity.where(provider_id: provider_id, provider_identity_key: key, active: true)
                                                           .limit(2).select_map(:principal_id)
              return unless ids.one? && ids.first.is_a?(Integer) && ids.first.positive?

              Legion::Data::Model::Identity::Principal.where(id: ids.first, kind: 'human', active: true).get(:id)
            rescue Sequel::Error => e
              handle_exception(e, level: :warn, operation: 'knowledge.corpus_identity.mapped_principal')
              nil
            end
          end
        end
      end
    end
  end
end
