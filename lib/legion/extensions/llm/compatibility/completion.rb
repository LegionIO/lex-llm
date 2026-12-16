# frozen_string_literal: true

require_relative '../canonical'
require_relative '../provider_contract'

module Legion
  module Extensions
    module Llm
      module Compatibility
        # Explicit input/result boundary. Never called by ordinary Request.build.
        module Completion
          extend Legion::Logging::Helper

          Context = ::Data.define(:request, :profile)
          LEGACY_POLICIES = %i[params_first schema_first reject_conflicts].freeze

          module_function

          def normalize(request:, legacy_policy:, response_format: nil, schema: nil, params: nil, **) # rubocop:disable Metrics/ParameterLists
            raise Errors::InvalidResponseFormat.new(constraint: :compatibility_policy) unless request.is_a?(Canonical::Request) && LEGACY_POLICIES.include?(legacy_policy)

            sampling = params.nil? ? request.params : Canonical::Request.normalize_params!(params, 'Compatibility::Completion.normalize')
            explicit_input = !response_format.nil? || !request.response_format.nil?
            explicit = response_format.nil? ? request.response_format : typed(value: response_format)
            raise Errors::InvalidResponseFormat.new(constraint: :conflicting_controls) if request.response_format && explicit != request.response_format

            # Capture the caller profile before legacy carriers are converted.
            # A legacy Params/schema value must not make an old consumer expect
            # first-class refusal/identity fields.
            profile = explicit_input ? :response_format : :baseline
            legacy_format = sampling&.response_format
            if explicit
              [(legacy(value: legacy_format) unless legacy_format.nil?), (legacy_schema(value: schema) if schema)].compact.each do |value|
                raise Errors::InvalidResponseFormat.new(constraint: :conflicting_controls) unless value == explicit
              end
              format = explicit
            else
              format = legacy_winner(format: legacy_format, schema:, policy: legacy_policy)
            end
            clean_params = sampling && Canonical::Params.from_hash(sampling.to_h.merge(response_format: nil))
            normalized = Canonical::Request.new(**request.to_h, params: clean_params, response_format: format)
            Context.new(request: normalized, profile:)
          end

          def typed(value:, **)
            value.is_a?(Canonical::ResponseFormat) ? value : Canonical::ResponseFormat.from_hash(value)
          end

          def legacy_winner(format:, schema:, policy:, **)
            case policy
            when :params_first
              return legacy(value: format) if format
              return legacy_schema(value: schema) if schema
            when :schema_first
              return legacy_schema(value: schema) if schema
              return legacy(value: format) if format
            when :reject_conflicts
              first = legacy(value: format) if format
              second = legacy_schema(value: schema) if schema
              raise Errors::InvalidResponseFormat.new(constraint: :conflicting_controls) if first && second && first != second

              return first || second
            end
            nil
          end

          def legacy(value:, **)
            return Canonical::ResponseFormat.build(type: value) if value.is_a?(::String)
            raise Errors::InvalidResponseFormat.new(constraint: :legacy_format) unless value.is_a?(::Hash)

            hash = control_hash(value:)
            return Canonical::ResponseFormat.from_hash(hash) unless hash.key?(:json_schema)
            raise Errors::InvalidResponseFormat.new(constraint: :legacy_envelope) unless hash[:type].to_s == 'json_schema' && (hash.keys - %i[type json_schema]).empty?

            envelope = control_hash(value: hash[:json_schema])
            Canonical::ResponseFormat.from_hash(envelope.merge(type: :json_schema))
          end

          def legacy_schema(value:, **)
            value = value.to_h unless value.is_a?(::Hash) || !value.respond_to?(:to_h)
            raise Errors::InvalidResponseFormat.new(field: :schema, constraint: :object) unless value.is_a?(::Hash)

            # A schema envelope declares its schema member; a raw JSON Schema
            # retains every property/keyword and never gains implicit strictness.
            keys = value.keys.map(&:to_s)
            if keys.include?('schema') && (keys - %w[schema name description strict]).empty?
              Canonical::ResponseFormat.from_hash(control_hash(value:).merge(type: :json_schema))
            else
              Canonical::ResponseFormat.build(type: :json_schema, schema: value)
            end
          end

          def control_hash(value:, **)
            raise Errors::InvalidResponseFormat.new(constraint: :object) unless value.is_a?(::Hash)

            value.each_with_object({}) do |(key, item), hash|
              raise Errors::InvalidResponseFormat.new(constraint: :control_key) unless key.is_a?(::String) || key.is_a?(::Symbol)

              key = key.to_sym
              raise Errors::InvalidResponseFormat.new(constraint: :duplicate_control) if hash.key?(key)

              hash[key] = item
            end
          end

          def project_response(response:, profile:, projection_state: nil, **)
            return response if profile == :response_format
            raise Errors::InvalidResponseFormat.new(constraint: :result_profile) unless profile == :baseline
            return response if response.refusal.nil? && response.tool_calls.none?(&:execution_id)

            refusal = response.refusal
            metadata = response.metadata.dup
            metadata[:refusal] = { text: refusal, stop_reason: response.stop_reason } unless refusal.nil?
            text = response.text
            unless refusal.nil?
              text = projection_state[:content] if projection_state
              text = if refusal.start_with?(text)
                       refusal
                     elsif text.start_with?(refusal)
                       text
                     else
                       [text, refusal].join("\n")
                     end
            end
            calls = response.tool_calls.map do |call|
              next call unless call.execution_id

              Canonical::ToolCall.new(**call.to_h, execution_id: nil, metadata: call.metadata.merge(execution_id: call.execution_id))
            end
            Canonical::Response.new(**response.to_h, text:, refusal: nil, tool_calls: calls, metadata:,
                                                     stop_reason: response.stop_reason == :refusal ? :error : response.stop_reason)
          end

          def project_chunk(chunk:, profile:, projection_state: nil, **)
            metadata = chunk.metadata
            if profile == :response_format
              return chunk unless metadata.key?(:refusal_snapshot)

              return Canonical::Chunk.new(**chunk.to_h, metadata: metadata.except(:refusal_snapshot))
            end

            values = chunk.to_h
            refusal_delta = chunk.refusal_delta?
            if refusal_delta || chunk.text_delta?
              delta = project_baseline_delta(
                delta: chunk.delta.to_s,
                channel: refusal_delta ? :refusal : :content,
                state: projection_state,
                snapshot: refusal_delta ? metadata[:refusal_snapshot] : nil
              )
              return nil if delta.empty?

              values[:delta] = delta
              if refusal_delta
                values[:type] = :text_delta
                values[:metadata] = metadata.merge(refusal: true).except(:refusal_snapshot)
              end
            end
            if chunk.stop_reason == :refusal
              values[:stop_reason] = :error
              values[:metadata] = { **values[:metadata], refusal: true }
            end
            call = chunk.tool_call
            if call.is_a?(Canonical::ToolCall) && call.execution_id
              values[:tool_call] = Canonical::ToolCall.new(**call.to_h, execution_id: nil, metadata: call.metadata.merge(execution_id: call.execution_id))
            elsif call.is_a?(::Hash) && (call[:execution_id] || call['execution_id'])
              execution_id = call[:execution_id] || call['execution_id']
              metadata = call[:metadata] || call['metadata'] || {}
              values[:tool_call] = call.except(:execution_id, 'execution_id', :metadata, 'metadata').merge(
                metadata: metadata.except(:execution_id, 'execution_id').merge(execution_id:)
              )
            end
            Canonical::Chunk.from_hash(values)
          end

          def project_baseline_delta(delta:, channel:, state:, snapshot: nil, **)
            return delta if state.nil?

            previous = state[channel]
            current = snapshot.nil? ? previous + delta : snapshot
            other = state[channel == :content ? :refusal : :content]
            state[channel] = current
            return delta if other.empty?
            return current[[other.length, previous.length].max..].to_s if current.start_with?(other)
            return '' if other.start_with?(current)

            delta
          end
        end
      end
    end
  end
end
