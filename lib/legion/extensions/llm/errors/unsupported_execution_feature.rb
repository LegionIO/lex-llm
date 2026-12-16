# frozen_string_literal: true

require 'faraday'
require 'legion/logging'
require_relative '../error'
require_relative '../routing/provider_outcome'

module Legion
  module Extensions
    module Llm
      module Errors
        # Missing implementation support is a request contract failure, not an outage.
        class UnsupportedExecutionFeature < Legion::Extensions::Llm::BadRequestError
          include Legion::Logging::Helper

          attr_reader :outcome

          def initialize(**)
            @outcome = Legion::Extensions::Llm::Routing::ProviderOutcome.new(
              kind: :invalid_request, reason: 'unsupported_execution_feature'
            )
            super(nil, 'Required execution feature is not supported')
          end
        end
      end
    end
  end
end
