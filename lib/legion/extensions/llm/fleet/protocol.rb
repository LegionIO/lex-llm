# frozen_string_literal: true

require_relative '../provider_contract'
require_relative 'contract_error'

module Legion
  module Extensions
    module Llm
      module Fleet
        # Baseline and feature-specific fleet envelope and argument contracts.
        module Protocol
          # Existing producers keep the baseline. Feature-aware producers select
          # v4 explicitly only after endpoint negotiation.
          VERSION = 3
          STRUCTURED_PROFILE_VERSION = 4
          RESPONSE_FORMAT_VERSION = STRUCTURED_PROFILE_VERSION
          SUPPORTED_VERSIONS = [VERSION, STRUCTURED_PROFILE_VERSION].freeze
          MESSAGE_ARGUMENTS = %i[
            messages tools params headers thinking tool_prefs response_format required_features metadata
          ].freeze
          V4_ARGUMENTS = {
            chat: MESSAGE_ARGUMENTS,
            stream_chat: MESSAGE_ARGUMENTS,
            count_tokens: %i[messages params required_features metadata].freeze,
            embed: %i[text dimensions params headers required_features metadata].freeze,
            image: %i[prompt size with mask params headers required_features metadata].freeze,
            transcribe: %i[audio_file language params headers required_features metadata].freeze,
            translate: %i[audio_file language params headers required_features metadata].freeze,
            speak: %i[text voice params required_features metadata].freeze,
            moderate: %i[input required_features metadata].freeze
          }.freeze
          REQUEST_TYPE = 'llm.fleet.request'

          RESPONSE_TYPE = 'llm.fleet.response'
          ERROR_TYPE = 'llm.fleet.error'

          # P4: v1 legacy options rejected at both edges (one list).
          LEGACY_FIELDS = %i[schema_version request_type fleet_correlation_id].freeze

          # Every request is exact-execution (06 P2): the marker is REQUIRED and
          # must equal this value (it names the contract semantics, not the
          # protocol version). Marker absence is rejected.
          EXACT_EXECUTION_CONTRACT = 'exact_offering_v1'
          EXACT_REQUIRED_FIELDS = %i[
            execution_contract offering_id provider provider_instance model operation
          ].freeze
          EXACT_SIGNED_SCALAR_CLAIMS = %i[
            execution_contract offering_id
          ].freeze

          # The complete required envelope field set (06 E2) — the 16 protocol
          # fields plus the two exact fields. Both edges (FleetRequest and
          # ProviderResponder) consume this one list.
          REQUIRED_FIELDS = %i[
            request_id correlation_id idempotency_key operation provider provider_instance model params reply_to
            message_context caller trace_context signed_token timeout_seconds expires_at protocol_version
            execution_contract offering_id
          ].freeze

          module_function

          # Producers project typed controls before signing the exact wire values.
          def serialize_arguments(params:, version:, operation:, **)
            raise ContractError, 'fleet invocation params must be a Hash' unless params.is_a?(::Hash)

            validate_arguments!(params:, version:, operation:)
            wire = serialize_wire_value(params)
            if version == RESPONSE_FORMAT_VERSION && (wire[:response_format] || wire['response_format'])
              key = wire.key?('required_features') ? 'required_features' : :required_features
              existing = wire[key] || []
              raise ContractError, 'required_features must be an Array of Strings' unless existing.is_a?(::Array) && existing.all?(::String)

              wire[key] = existing | [ProviderContract::RESPONSE_FORMAT_FEATURE]
            end
            wire
          end

          def require_wire_arguments(params:, version:, operation:, **)
            return params unless version == RESPONSE_FORMAT_VERSION

            validate_arguments!(params:, version:, operation:)
            validate_wire_value!(params)
            params
          end

          def validate_wire_value!(value)
            case value
            when nil, true, false, String, Integer
              value
            when Float
              raise ContractError, 'fleet arguments must contain finite numbers' unless value.finite?
            when Array
              value.each { |item| validate_wire_value!(item) }
            when Hash
              seen = {}
              value.each do |key, item|
                raise ContractError, 'fleet argument keys must be String or Symbol' unless key.is_a?(String) || key.is_a?(Symbol)
                raise ContractError, 'duplicate fleet argument spelling' if seen[key.to_s]

                seen[key.to_s] = true
                validate_wire_value!(item)
              end
            else
              raise ContractError, "fleet invocation contains unprojected executable value #{value.class}"
            end
          end

          def serialize_wire_value(value)
            case value
            when nil, true, false, String, Integer
              value
            when Symbol
              value.to_s
            when Float
              raise ContractError, 'fleet arguments must contain finite numbers' unless value.finite?

              value
            when Array
              value.map { |item| serialize_wire_value(item) }
            when Hash
              value.each_with_object({ seen: {}, value: {} }) do |(key, item), wire|
                raise ContractError, 'fleet argument keys must be String or Symbol' unless key.is_a?(String) || key.is_a?(Symbol)

                spelling = key.to_s
                raise ContractError, 'duplicate fleet argument spelling' if wire[:seen].key?(spelling)

                wire[:seen][spelling] = true
                wire[:value][key] = serialize_wire_value(item)
              end.fetch(:value)
            else
              canonical = value.class.name.to_s.start_with?('Legion::Extensions::Llm::Canonical::')
              raise ContractError, "fleet invocation contains unprojected executable value #{value.class}" unless canonical && value.respond_to?(:to_h)

              serialize_wire_value(value.to_h)
            end
          end

          # Workers validate only after token verification; producers validate before send.
          def validate_arguments!(params:, version:, operation:, **)
            raise ContractError, 'fleet invocation params must be a Hash' unless params.is_a?(Hash)

            keys = params.keys.map do |key|
              raise ContractError, 'fleet argument keys must be String or Symbol' unless key.is_a?(String) || key.is_a?(Symbol)

              key.to_sym
            end
            raise ContractError, 'duplicate fleet argument spelling' unless keys.uniq.length == keys.length

            unless version == RESPONSE_FORMAT_VERSION
              feature_controls = params.any? do |key, value|
                %i[response_format required_features].include?(key.to_sym) && !value.nil?
              end
              raise ContractError, 'feature controls require fleet protocol v4' if feature_controls

              return
            end

            allowed = V4_ARGUMENTS[operation.to_s.to_sym]
            raise ContractError, 'unsupported v4 operation' unless allowed
            raise ContractError, 'unknown v4 execution control' unless (keys - allowed).empty?
          end
        end
      end
    end
  end
end
