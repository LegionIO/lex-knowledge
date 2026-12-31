# frozen_string_literal: true

require 'legion/data'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Knowledge
      # Only trusted in-process calls omit the request. The HTTP host always
      # supplies the middleware result, including nil for an unresolved caller.
      PROCESS_CALL = Object.new.freeze
      # Shared by the request runners and the identity helper.

      module Helpers
        module CorpusIdentity
          extend Legion::Data::Helper
          extend Legion::Logging::Helper

          IDENTITY_MODELS = %w[identity/providers identity/identity identity/principal].freeze
          private_constant :IDENTITY_MODELS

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

            # Inline text belongs to the authenticated caller. A signed login
            # does not inherit the process's identity record or display name.
            def content_owner(request_identity:, **)
              return current if request_identity.equal?(Legion::Extensions::Knowledge::PROCESS_CALL)

              principal = for_request(request_identity: request_identity)
              return unless principal

              { access_scope: 'private', identity_principal_id: principal, identity_id: nil, identity_canonical_name: nil }.freeze
            end

            # A request may use the process's files only as their existing
            # owner. A standalone process can still preview an unowned folder.
            def source_owner(request_identity:, require_principal: false, **)
              owner = current
              if request_identity.equal?(Legion::Extensions::Knowledge::PROCESS_CALL)
                return if require_principal && owner.empty?

                return owner
              end

              owner if !owner.empty? && owner[:identity_principal_id] == for_request(request_identity: request_identity)
            end

            def process_owner?(request_identity:, **)
              request_identity.equal?(Legion::Extensions::Knowledge::PROCESS_CALL) || !source_owner(request_identity: request_identity).nil?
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

            def identity_models_ready?(**)
              unless Legion::Data.connected?
                log.debug('action=resolve_principal status=skipped reason=data_offline')
                return false
              end

              # The model registry can outlive a connection. A later setup
              # may disable autoload or leave models bound to the old database.
              loaded = Legion::Data::Models.loaded_models
              unless loaded && IDENTITY_MODELS.all? { |name| loaded.include?(name) }
                log.debug('action=resolve_principal status=skipped reason=models_unloaded')
                return false
              end

              connection = data_connection
              models = [Legion::Data::Model::Identity::Provider, Legion::Data::Model::Identity::Identity, Legion::Data::Model::Identity::Principal]
              ready = models.all? { |model| model.db.equal?(connection) }
              log.debug('action=resolve_principal status=skipped reason=stale_binding') unless ready
              ready
            end

            def mapped_principal(provider:, key:)
              return unless identity_models_ready?

              provider_record = Legion::Data::Model::Identity::Provider[name: provider, enabled: true, facing: %w[human both]]
              return unless provider_record

              provider_id = provider_record[:id]

              ids = Legion::Data::Model::Identity::Identity.where(provider_id: provider_id, provider_identity_key: key, active: true)
                                                           .limit(2).select_map(:principal_id)
              return unless ids.one? && ids.first.is_a?(Integer) && ids.first.positive?

              principal = Legion::Data::Model::Identity::Principal[ids.first]
              return unless principal && principal[:kind] == 'human' && principal[:active] == true

              principal[:id]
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
