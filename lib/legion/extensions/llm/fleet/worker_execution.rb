# frozen_string_literal: true

require 'concurrent'

require 'legion/extensions/llm/fleet/protocol'
require 'legion/extensions/llm/fleet/settings'
require 'legion/extensions/llm/fleet/token_validator'
require 'legion/extensions/llm/fleet/fleet_envelope'
require 'legion/extensions/llm/canonical'
require 'legion/extensions/llm/provider_contract'
require 'legion/extensions/llm/taxonomies'
require 'legion/extensions/llm/inventory/errors'
require 'legion/extensions/llm/inventory/identity'
require 'legion/extensions/llm/inventory/registry'

module Legion
  module Extensions
    module Llm
      module Fleet
        # Applies responder-side policy and executes a fleet request against
        # the captured registry callable. Protocol v3: exact execution only —
        # one dispatch path (06 W1/W3), no provider-object topology.
        module WorkerExecution
          include Legion::Logging::Helper
          extend Legion::Logging::Helper

          class PolicyError < StandardError; end

          @idempotency_keys = Concurrent::Map.new
          @idempotency_mutex = Mutex.new

          module_function

          # The single dispatch entry (06 W1).
          def call(envelope:, registry:)
            raise PolicyError, 'WorkerExecution.call requires registry' if registry.nil?

            envelope = FleetEnvelope.wrap(envelope)
            validate_protocol_version!(envelope)
            claims = nil
            idempotency_key = nil
            claims = validate_identity!(envelope)
            validate_policy!(envelope)
            idempotency_key = validate_idempotency!(envelope)
            response = dispatch!(envelope:, registry:)
            mark_idempotency_success!(idempotency_key) if idempotency_key
            TokenValidator.mark_replay!(claims[:jti]) if claims.is_a?(Hash)
            response
          rescue TokenError => e
            handle_exception(e, level: :warn, handled: false, operation: 'llm.fleet.worker_execution.identity')
            release_idempotency!(idempotency_key) if idempotency_key
            release_replay!(claims)
            raise PolicyError, e.message
          rescue StandardError => e
            handle_exception(e, level: :warn, handled: false, operation: 'llm.fleet.worker_execution.call')
            release_idempotency!(idempotency_key) if idempotency_key
            release_replay!(claims)
            raise
          end

          def validate_protocol_version!(envelope)
            version = envelope.protocol_version
            return if version.nil? && !feature_controls?(envelope)
            raise ContractError, 'protocol_version is required for feature-bearing requests' if version.nil?
            return if Protocol::SUPPORTED_VERSIONS.include?(version)

            raise ContractError,
                  "unsupported fleet protocol_version #{version.inspect}"
          end

          def feature_controls?(envelope)
            params = envelope.params
            params.is_a?(Hash) && params.any? do |key, value|
              %i[response_format required_features].include?(key.to_sym) && !value.nil?
            end
          end

          def validate_identity!(envelope)
            return true unless responder_setting(:require_auth, default: true)

            TokenValidator.validate!(token: envelope.signed_token, envelope: envelope.data)
          end

          # W6 fail-closed: require_policy with no policy engine configured
          # RAISES. The v2 warn-and-allow is deleted.
          def validate_policy!(_envelope)
            return true unless responder_setting(:require_policy, default: false)

            raise PolicyError, 'require_policy is enabled but no policy engine is configured'
          end

          def validate_idempotency!(envelope)
            return nil unless responder_setting(:require_idempotency, default: true)

            key = envelope.idempotency_key
            raise PolicyError, 'fleet idempotency_key is required' if key.to_s.empty?

            reserve_idempotency_key!(key.to_s)
            key.to_s
          end

          ERRORS = Legion::Extensions::Llm::Inventory::Errors
          IDENTITY = Legion::Extensions::Llm::Inventory::Identity

          # The one dispatcher (06 W3): the exact resolution chain (W2). The
          # claim's offering_id value is the lane's 5 tuple (field name kept for
          # protocol continuity, D4); the claim resolves a lane exactly. The
          # REQUESTED operation (envelope) is what gets dispatched — the lane
          # constrains type/model/instance, the operation is a request property.
          def dispatch!(envelope:, registry:)
            snapshot = registry.snapshot
            instance_key = IDENTITY::InstanceKey.new(
              provider_family: envelope.provider, instance_id: envelope.provider_instance
            )
            record = available_record!(snapshot, instance_key)
            operation = exact_operation(envelope)
            lane = exact_lane!(snapshot, record, envelope, operation)
            params = exact_params(envelope)
            lease = registry.acquire(callable_handle: lane.callable_handle)
            begin
              validate_callable_features!(lease.callable, params:)
              dispatch_operation(lease.callable, operation, lane.model, params)
            ensure
              lease.release
            end
          end

          def available_record!(snapshot, instance_key)
            record = snapshot.instance(instance_key: instance_key)
            raise ERRORS::ExactOfferingMismatchError, 'instance is absent, initializing, or unavailable' unless record && record.availability.state == :available

            record
          end

          # The exact lane the claim names: the 5-tuple claim value must parse
          # and validate, resolve in the snapshot, and agree with the activated
          # instance, the envelope's operation type, and the envelope's model.
          # The operation is a request property matched against the lane type —
          # the lane's operation member is the representative of its type, not
          # the identity.
          def exact_lane!(snapshot, record, envelope, operation)
            IDENTITY.validate_lane_id!(value: envelope.offering_id)
            lane = snapshot.lane(lane_id: envelope.offering_id)
            raise ERRORS::ExactOfferingMismatchError, 'lane_id not on the activated instance' if lane.nil?
            unless lane.instance_key == record.instance_key && lane.callable_handle.equal?(record.callable_handle)
              raise ERRORS::ExactOfferingMismatchError, 'lane does not belong to the activated instance'
            end

            require_matching_operation!(lane, operation)
            require_matching_model!(lane, envelope)
            lane
          end

          # 06 §5: an unknown operation is a contract error at the worker.
          def exact_operation(envelope)
            Legion::Extensions::Llm::Taxonomies.normalize_operation(value: envelope.operation)
          rescue Legion::Extensions::Llm::Inventory::Errors::ValidationError
            raise ContractError, "unsupported exact operation: #{envelope.operation}"
          end

          def require_matching_operation!(lane, operation)
            lane_type = Legion::Extensions::Llm::Taxonomies.lane_type_for(operation: lane.operation)
            return if Legion::Extensions::Llm::Taxonomies.lane_type_for(operation: operation) == lane_type

            raise ERRORS::ExactOfferingMismatchError, "operation #{operation} does not match the claimed lane type"
          end

          def require_matching_model!(lane, envelope)
            model = IDENTITY.normalize_text(value: envelope.model, field: :model)
            raise ERRORS::ExactOfferingMismatchError, 'model does not match the lane' unless lane.model == model

            model
          end

          # W5 params strictness: no :model key (the Selection-derived model is
          # untouchable), no duplicate param spellings. Shape violations are
          # contract errors (06 §5), not offering mismatches.
          def exact_params(envelope)
            raw = envelope.params || {}
            raise ContractError, 'params must be a Hash' unless raw.is_a?(Hash)

            params = {}
            raw.each do |key, value|
              sym = key.respond_to?(:to_sym) ? key.to_sym : key
              raise ContractError, "duplicate param spelling for #{sym}" if params.key?(sym)

              params[sym] = value
            end
            raise ContractError, 'params must not contain model' if params.key?(:model)

            Protocol.validate_arguments!(
              params: params,
              version: envelope.protocol_version || Protocol::VERSION,
              operation: envelope.operation
            )
            params
          end

          def validate_callable_features!(callable, params:)
            required = params[:required_features]
            if params.key?(:response_format) && !params[:response_format].nil?
              raise ContractError, 'required_features must be an Array of Strings' unless required.nil? || required.is_a?(Array)

              required = (required || []) | [ProviderContract::RESPONSE_FORMAT_FEATURE]
            end
            return if required.nil?
            raise ContractError, 'required_features must be an Array of Strings' unless required.is_a?(Array) && required.all?(String)

            ProviderContract.require_features!(callable:, required_features: required)
          end

          # W4 — the named rehydration boundary: the ONLY place serialized wire
          # messages become Canonical::Message. Non-Hash/non-Message elements
          # are contract errors.
          def rehydrate_wire_messages(value)
            Array(value).map do |message|
              next message if message.is_a?(Canonical::Message)

              unless message.is_a?(Hash)
                raise ContractError,
                      "fleet wire message must be a serialized Canonical::Message, got #{message.class}"
              end

              Canonical::Message.from_hash(message)
            end
          end

          # Strip transport controls for every operation after feature admission.
          # Rehydrate message-operation controls at the same boundary as messages;
          # other operation params retain their operation-specific wire contract.
          def rehydrate_wire_controls(params:, operation: nil, **)
            normalized = params.dup
            normalized.delete(:required_features)
            normalized.delete(:metadata)
            normalized.delete(:response_format) if normalized[:response_format].nil?
            return normalized unless operation.nil? || %i[chat stream_chat count_tokens].include?(operation)

            if normalized.key?(:response_format)
              value = normalized[:response_format]
              normalized[:response_format] =
                if value.is_a?(Canonical::ResponseFormat)
                  value
                else
                  Canonical::ResponseFormat.from_hash(value)
                end
            end
            normalized[:tools] = Legion::Extensions::Llm::Canonical::Request.normalize_tools(params[:tools], "Fleet::WorkerExecution##{operation}") if params.key?(:tools)
            normalized[:params] = Legion::Extensions::Llm::Canonical::Request.normalize_params!(params[:params], "Fleet::WorkerExecution##{operation}") if params.key?(:params)
            normalized[:thinking] = Legion::Extensions::Llm::Canonical::Request.normalize_thinking!(params[:thinking], "Fleet::WorkerExecution##{operation}") if params.key?(:thinking)
            normalized
          rescue ArgumentError => e
            raise Legion::Extensions::Llm::Fleet::ContractError, e.message, cause: e
          end

          def dispatch_operation(callable, operation, model, params)
            params = rehydrate_wire_controls(params:, operation:)

            case operation
            when :chat
              callable.chat(rehydrate_wire_messages(require_param!(params, :messages, operation)), model: model,
                                                                                                   **params.except(:messages))
            when :stream_chat
              callable.stream_chat(rehydrate_wire_messages(require_param!(params, :messages, operation)), model: model,
                                                                                                          **params.except(:messages))
            when :count_tokens
              callable.count_tokens(messages: rehydrate_wire_messages(require_param!(params, :messages, operation)), model: model,
                                    **params.except(:messages))
            when :embed
              callable.embed(text: require_param!(params, :text, operation), model: model, **params.except(:text))
            when :image
              dispatch_image(callable, model, params)
            when :transcribe
              dispatch_audio(callable, :transcribe, model, params)
            when :translate
              dispatch_audio(callable, :translate, model, params)
            when :speak
              dispatch_speak(callable, model, params)
            when :moderate
              callable.moderate(input: require_param!(params, :input, operation), model: model, **params.except(:input))
            else
              raise ContractError, "unsupported exact operation: #{operation}"
            end
          end

          def dispatch_image(callable, model, params)
            require_param!(params, :prompt, :image)
            require_param!(params, :size, :image)
            callable.image(prompt: params[:prompt], model: model, **params.except(:prompt))
          end

          def dispatch_audio(callable, operation, model, params)
            require_param!(params, :audio_file, operation)
            raise ContractError, "#{operation} requires the language key" unless params.key?(:language)

            callable.public_send(
              operation, params[:audio_file], model: model, language: params[:language],
                                              **params.except(:audio_file, :model, :language)
            )
          end

          def dispatch_speak(callable, model, params)
            require_param!(params, :text, :speak)
            callable.speak(params[:text], model: model, voice: params[:voice], **params.except(:text, :model, :voice))
          end

          def require_param!(params, key, operation)
            raise ContractError, "#{operation} requires the #{key} param" unless params.key?(key)

            params[key]
          end

          def reset_idempotency_cache!
            @idempotency_keys = Concurrent::Map.new
            @idempotency_mutex = Mutex.new
          end

          def mark_idempotency_success!(key)
            @idempotency_mutex.synchronize do
              @idempotency_keys[key.to_s] = { state: :complete, expires_at: Time.now.to_i + idempotency_ttl_seconds }
            end
          end

          def release_idempotency!(key)
            @idempotency_mutex.synchronize { @idempotency_keys.delete(key.to_s) }
          end

          def release_replay!(claims)
            return unless claims.is_a?(Hash) && claims[:jti]

            TokenValidator.release_replay!(claims[:jti])
          end

          MAX_IDEMPOTENCY_ENTRIES = 100_000

          def purge_idempotency_cache!
            @idempotency_mutex.synchronize do
              now = Time.now.to_i
              @idempotency_keys.each_pair do |key, entry|
                @idempotency_keys.delete(key) if entry[:expires_at] <= now
              end
              evict_oldest_idempotency_entries! if @idempotency_keys.size > MAX_IDEMPOTENCY_ENTRIES
            end
          end

          def evict_oldest_idempotency_entries!
            sorted = @idempotency_keys.each_pair.sort_by { |_key, entry| entry[:expires_at] }
            sorted.first(@idempotency_keys.size - MAX_IDEMPOTENCY_ENTRIES).each_key do |key|
              @idempotency_keys.delete(key)
            end
          end

          def reserve_idempotency_key!(key)
            @idempotency_mutex.synchronize do
              now = Time.now.to_i
              existing = @idempotency_keys[key]
              raise PolicyError, 'duplicate fleet idempotency key' if existing && existing[:expires_at] > now

              @idempotency_keys[key] = { state: :inflight, expires_at: now + idempotency_ttl_seconds }
            end
          end

          def idempotency_ttl_seconds
            ttl = responder_setting(:idempotency_ttl_seconds, default: 600).to_i
            ttl.positive? ? ttl : 600
          end

          def responder_setting(key, default:)
            value = Settings.value(:fleet, :responder, key, default: nil)
            return auth_required? if key == :require_auth && value.nil?
            return default if value.nil?

            value
          end

          def auth_required?
            Settings.value(:fleet, :auth, :require_signed_token, default: true) != false
          end
        end
      end
    end
  end
end
