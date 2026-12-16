# frozen_string_literal: true

require 'spec_helper'
require 'legion/crypt'
require 'legion/extensions/llm/fleet/provider_responder'
require 'legion/extensions/llm/fleet/worker_execution'
require 'legion/extensions/llm/transport/messages/fleet_error'
require 'legion/extensions/llm/transport/messages/fleet_request'
require 'legion/extensions/llm/transport/messages/fleet_response'

RSpec.describe Legion::Extensions::Llm::Fleet::Protocol do
  let(:protocol) { described_class }
  let(:format) do
    Legion::Extensions::Llm::Canonical::ResponseFormat.build(
      type: :json_schema,
      name: 'answer',
      schema: { type: 'object', properties: { answer: { type: 'string' } } },
      strict: true
    )
  end

  it 'keeps v3 as the default while explicitly advertising v4 support (FW01/FW02)' do
    expect(protocol::VERSION).to eq(3)
    expect(protocol::SUPPORTED_VERSIONS).to eq([3, 4])
    expect(protocol::RESPONSE_FORMAT_VERSION).to eq(4)
  end

  it 'admits ordinary v3 argument envelopes without requiring feature claims (FW01/FW08)' do
    expect do
      protocol.validate_arguments!(
        params: { messages: [{ role: 'user', content: 'hello' }] },
        version: 3,
        operation: :chat
      )
    end.not_to raise_error
  end

  it 'admits v4 typed controls through the explicit allowlist (FW03)' do
    expect do
      protocol.validate_arguments!(
        params: {
          messages: [{ role: 'user', content: 'hello' }],
          response_format: format.to_h,
          required_features: [Legion::Extensions::Llm::ProviderContract::RESPONSE_FORMAT_FEATURE]
        },
        version: 4,
        operation: :chat
      )
    end.not_to raise_error
  end

  it 'rejects unknown executable controls and feature controls in v3 (FW04/FW07)' do
    expect do
      protocol.validate_arguments!(params: { messages: [], unknown_control: true }, version: 4, operation: :chat)
    end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /unknown v4 execution control/)

    expect do
      protocol.validate_arguments!(params: { messages: [], response_format: format.to_h }, version: 3, operation: :chat)
    end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /require fleet protocol v4/)
  end

  it 'preserves missing-version baseline in-process calls but requires v4 for features (FW06)' do
    baseline = Legion::Extensions::Llm::Fleet::FleetEnvelope.new(data: { params: { messages: [] } })
    feature = Legion::Extensions::Llm::Fleet::FleetEnvelope.new(
      data: { params: { messages: [], response_format: format.to_h } }
    )

    expect { Legion::Extensions::Llm::Fleet::WorkerExecution.validate_protocol_version!(baseline) }.not_to raise_error
    expect do
      Legion::Extensions::Llm::Fleet::WorkerExecution.validate_protocol_version!(feature)
    end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /required for feature-bearing/)
  end

  it 'strictly rehydrates v4 response formats and removes transport-only controls (FW03/FW07)' do
    params = {
      response_format: format.to_h,
      required_features: [Legion::Extensions::Llm::ProviderContract::RESPONSE_FORMAT_FEATURE],
      metadata: { harmless: true }
    }
    rehydrated = Legion::Extensions::Llm::Fleet::WorkerExecution.rehydrate_wire_controls(params: params)

    expect(rehydrated[:response_format]).to be_a(Legion::Extensions::Llm::Canonical::ResponseFormat)
    expect(rehydrated).not_to have_key(:required_features)
    expect(rehydrated).not_to have_key(:metadata)
    expect(
      Legion::Extensions::Llm::Fleet::WorkerExecution.rehydrate_wire_controls(
        params: { response_format: nil }, operation: :chat
      )
    ).not_to have_key(:response_format)
    expect do
      Legion::Extensions::Llm::Fleet::WorkerExecution.rehydrate_wire_controls(
        params: { response_format: format.to_h.merge(strcit: true) }
      )
    end.to raise_error(Legion::Extensions::Llm::Errors::InvalidResponseFormat)
  end

  it 'requires features from the exact callable rather than inherited declarations (FW03/FW04)' do
    modern_class = Class.new
    modern_class.const_set(
      :EXECUTION_FEATURES,
      [Legion::Extensions::Llm::ProviderContract::RESPONSE_FORMAT_FEATURE].freeze
    )
    legacy = Class.new.new
    modern = modern_class.new

    expect(Legion::Extensions::Llm::ProviderContract.execution_features(callable: modern)).to include(
      Legion::Extensions::Llm::ProviderContract::RESPONSE_FORMAT_FEATURE
    )
    expect do
      Legion::Extensions::Llm::ProviderContract.require_features!(
        callable: legacy,
        required_features: [Legion::Extensions::Llm::ProviderContract::RESPONSE_FORMAT_FEATURE]
      )
    end.to raise_error(Legion::Extensions::Llm::Errors::UnsupportedExecutionFeature)
  end

  it 'authenticates v4 protocol version while retaining the complete params claim (FW04/FW08)' do
    expires_at = (Time.now.utc + 60).iso8601
    envelope = {
      protocol_version: 4,
      request_id: 'req-1', correlation_id: 'corr-1', idempotency_key: 'idem-1', operation: :chat,
      provider: :vllm, provider_instance: :one, model: 'model', reply_to: 'reply',
      message_context: {}, params: { messages: [], response_format: format.to_h }, caller: {}, trace_context: {},
      timeout_seconds: 30, expires_at:, execution_contract: protocol::EXACT_EXECUTION_CONTRACT,
      offering_id: 'local:vllm:one:inference:model'
    }
    claims = envelope.merge(
      iss: 'legion-llm', aud: 'lex-llm-fleet-worker', exp: Time.now.to_i + 60,
      nbf: Time.now.to_i - 1, jti: 'jti-v4'
    )
    allow(Legion::Crypt).to receive(:cluster_secret).and_return('secret')
    allow(Legion::Crypt::JWT).to receive(:verify).and_return(claims)
    Legion::Extensions::Llm::Fleet::TokenValidator.reset_replay_cache!

    expect do
      Legion::Extensions::Llm::Fleet::TokenValidator.validate!(token: 'signed', envelope:)
    end.not_to raise_error

    allow(Legion::Crypt::JWT).to receive(:verify).and_return(claims.merge(protocol_version: 3))
    expect do
      Legion::Extensions::Llm::Fleet::TokenValidator.validate!(token: 'signed-2', envelope:)
    end.to raise_error(Legion::Extensions::Llm::Fleet::TokenError, /protocol_version claim mismatch/)
  end

  it 'echoes an explicitly admitted v4 profile instead of substituting global v3 (FW10)' do
    error = Legion::Extensions::Llm::Errors::InvalidResponseFormat.new(field: :response_format, constraint: :mode)
    message = Legion::Extensions::Llm::Transport::Messages::FleetError.new(
      protocol_version: 4, request_id: 'req', correlation_id: 'corr', reply_to: 'reply', code: 'invalid_request',
      message: error.message, error_class: error.class.name, retryable: false,
      metadata: { outcome: error.outcome.to_h }
    )

    expect(message.message[:protocol_version]).to eq(4)
    expect(message.message[:metadata][:outcome]).to eq(error.outcome.to_h)
  end
end
