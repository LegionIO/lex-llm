# frozen_string_literal: true

require_relative 'protocol'

module Legion
  module Extensions
    module Llm
      module Fleet
        # Shared validation helpers for strict fleet protocol v3 envelopes.
        module EnvelopeValidation
          private

          def reject_legacy_options!
            Fleet::Protocol::LEGACY_FIELDS.each do |key|
              raise ArgumentError, "#{key} is not supported by fleet protocol v3" if @options.key?(key) || @options.key?(key.to_s)
            end
          end

          def require_option!(key)
            return if @options.key?(key) && !@options[key].nil?

            raise ArgumentError, "#{key} is required"
          end

          # Transport messages require an explicit supported version. The direct
          # worker boundary has a separate missing-version compatibility rule.
          def require_protocol_version!
            version = @options[:protocol_version]
            raise ArgumentError, 'protocol_version is required' if version.nil?
            return if Fleet::Protocol::SUPPORTED_VERSIONS.include?(version)

            raise ArgumentError,
                  'protocol_version must be 3 or 4'
          end

          def validate_invocation_arguments!
            Fleet::Protocol.validate_arguments!(
              params: @options[:params] || {},
              version: @options[:protocol_version],
              operation: @options[:operation]
            )
          end
        end
      end
    end
  end
end
