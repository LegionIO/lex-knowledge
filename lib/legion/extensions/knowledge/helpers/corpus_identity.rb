# frozen_string_literal: true

module Legion
  module Extensions
    module Knowledge
      module Helpers
        module CorpusIdentity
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
          end
        end
      end
    end
  end
end
