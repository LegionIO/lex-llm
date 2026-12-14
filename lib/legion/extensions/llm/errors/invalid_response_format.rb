# frozen_string_literal: true

require 'faraday'
require 'legion/logging'
require_relative '../error'
require_relative '../routing/provider_outcome'

module Legion
  module Extensions
    module Llm
      module Errors
        # Safe, terminal validation failure: diagnostics never contain user schema data.
        class InvalidResponseFormat < Legion::Extensions::Llm::BadRequestError
          include Legion::Logging::Helper

          attr_reader :outcome

          def initialize(field: :response_format, constraint: :invalid, **)
            @outcome = Legion::Extensions::Llm::Routing::ProviderOutcome.new(
              kind: :invalid_request, reason: 'invalid_response_format',
              metadata: { field: field.to_s, constraint: constraint.to_s }
            )
            super(nil, "Invalid response format (#{field}: #{constraint})")
          end
        end
      end
    end
  end
end
