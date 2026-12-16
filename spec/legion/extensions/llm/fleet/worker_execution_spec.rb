# frozen_string_literal: true

require 'legion/crypt'
require 'legion/extensions/llm/fleet/worker_execution'
require 'support/ssot_registry_helpers'

RSpec.describe Legion::Extensions::Llm::Fleet::WorkerExecution do
  include SsotRegistryHelpers

  let(:key) { instance_key(family: 'vllm', instance: 'h200') }
  let(:callable) do
    Class.new do
      attr_reader :dispatched

      def initialize
        @dispatched = []
      end

      def chat(messages, model:, **rest)
        @dispatched << { operation: :chat, model: model, first: messages.first, rest: rest }
        Legion::Extensions::Llm::Canonical::Response.build(text: "#{model}:#{messages.first.text}", model: model)
      end
    end.new
  end
  let(:envelope) do
    {
      request_id: 'req-1',
      correlation_id: 'corr-1',
      idempotency_key: 'idem-1',
      operation: 'chat',
      provider: 'vllm',
      provider_instance: 'h200',
      model: 'gemma4',
      params: { messages: [{ role: 'user', content: 'hello' }] },
      reply_to: 'reply.1',
      message_context: {},
      caller: 'e2e',
      trace_context: {},
      signed_token: 'unsigned',
      timeout_seconds: 30,
      expires_at: (Time.now + 120).utc.iso8601,
      protocol_version: Legion::Extensions::Llm::Fleet::Protocol::VERSION,
      execution_contract: Legion::Extensions::Llm::Fleet::Protocol::EXACT_EXECUTION_CONTRACT,
      offering_id: Legion::Extensions::Llm::Inventory::Registry.snapshot
                                                               .lanes_for(instance_key: key).first.lane_id
    }
  end

  def activate!
    claim_and_activate(key: key, callable: callable, coordinator: probe_coordinator(key), model: 'gemma4')
  end

  before do
    Legion::Extensions::Llm::Inventory::Registry.reset!
    activate!
    described_class.reset_idempotency_cache!
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value).and_call_original
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
      .with(:fleet, :auth, :require_signed_token, default: true).and_return(false)
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
      .with(:fleet, :responder, :require_idempotency, default: nil).and_return(false)
  end

  it 'executes the exact request against the captured registry callable (W1/W2)' do
    response = described_class.call(envelope: envelope, registry: registry)

    expect(response).to be_a(Legion::Extensions::Llm::Canonical::Response)
    expect(response.text).to eq('gemma4:hello')
    expect(callable.dispatched.first[:first]).to be_a(Legion::Extensions::Llm::Canonical::Message)
  end

  it 'validates required features before stripping transport controls' do
    request = envelope.merge(
      protocol_version: 4,
      params: envelope[:params].merge(required_features: ['unsupported.feature'], metadata: { transport: true })
    )

    expect do
      described_class.call(envelope: request, registry: registry)
    end.to raise_error(Legion::Extensions::Llm::Errors::UnsupportedExecutionFeature)
    expect(callable.dispatched).to be_empty
  end

  it 'strips transport controls from exact non-message dispatches while preserving operation arguments' do
    strict_callable = Class.new do
      attr_reader :dispatched

      def initialize
        @dispatched = []
      end

      def embed(text:, model:, dimensions:, params:)
        @dispatched << { operation: :embed, text:, model:, dimensions:, params: }
        Legion::Extensions::Llm::Canonical::Response.build(text: 'embedded', model: model)
      end

      def moderate(input:, model:)
        @dispatched << { operation: :moderate, input:, model: }
        Legion::Extensions::Llm::Canonical::Response.build(text: 'moderated', model: model)
      end
    end.new
    canonical_params = Legion::Extensions::Llm::Canonical::Params.build(temperature: 0.25, metadata: { request: 'preserved' })

    [
      {
        operation: 'embed',
        params: {
          text: 'hello', dimensions: 3, required_features: [], metadata: { transport: true },
          params: { temperature: 0.25, metadata: { request: 'preserved' } }
        },
        supported: %i[embed]
      },
      {
        operation: 'embed',
        params: {
          text: 'typed', dimensions: 3, required_features: [], metadata: { transport: true },
          params: canonical_params
        },
        supported: %i[embed]
      },
      {
        operation: 'moderate',
        params: { input: 'hello', required_features: [], metadata: { transport: true } },
        supported: %i[moderate]
      }
    ].each_with_index do |request, index|
      request_key = instance_key(family: 'vllm', instance: "strict-#{index}")
      claim_and_activate(key: request_key, callable: strict_callable, coordinator: probe_coordinator(request_key),
                         model: 'gemma4', supported: request[:supported])
      request_envelope = envelope.merge(
        protocol_version: 4, provider_instance: request_key.instance_id, operation: request[:operation], params: request[:params],
        offering_id: registry.snapshot.lanes_for(instance_key: request_key).first.lane_id
      )

      expect { described_class.call(envelope: request_envelope, registry: registry) }.not_to raise_error
    end

    expect(strict_callable.dispatched).to include(
      operation: :embed, text: 'hello', model: 'gemma4', dimensions: 3,
      params: { temperature: 0.25, metadata: { request: 'preserved' } }
    )
    expect(strict_callable.dispatched).to include(operation: :moderate, input: 'hello', model: 'gemma4')
    expect(strict_callable.dispatched.first[:params][:metadata]).to eq(request: 'preserved')
    expect(strict_callable.dispatched).to include(
      operation: :embed, text: 'typed', model: 'gemma4', dimensions: 3, params: canonical_params
    )
    expect(strict_callable.dispatched[1][:params].metadata).to eq(request: 'preserved')
  end

  it 'treats nil response_format as absent for missing-version, v3, and v4 calls' do
    strict_callable = Class.new do
      attr_reader :call_count

      def initialize
        @call_count = 0
      end

      def chat(messages, model:)
        @call_count += 1
        Legion::Extensions::Llm::Canonical::Response.build(text: messages.first.content, model: model)
      end
    end.new
    strict_key = instance_key(family: 'vllm', instance: 'strict-nil')
    claim_and_activate(key: strict_key, callable: strict_callable, coordinator: probe_coordinator(strict_key),
                       model: 'gemma4', supported: %i[chat])
    base = envelope.merge(
      provider_instance: strict_key.instance_id, params: { messages: envelope[:params][:messages], response_format: nil },
      offering_id: registry.snapshot.lanes_for(instance_key: strict_key).first.lane_id
    )

    [nil, 3, 4].each do |version|
      request = version.nil? ? base : base.merge(protocol_version: version)

      expect { described_class.call(envelope: request, registry: registry) }.not_to raise_error
    end

    expect(strict_callable.call_count).to eq(3)
  end

  it 'rejects signed v4 requests downgraded by the received envelope before provider invocation' do
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
      .with(:fleet, :auth, :require_signed_token, default: true).and_return(true)
    allow(Legion::Crypt).to receive(:cluster_secret).and_return('lex55-fixture-secret-0123456789abcd')
    signed = envelope.merge(protocol_version: 4)
    token = Legion::Crypt::JWT.issue(
      signed.merge(aud: 'lex-llm-fleet-worker', nbf: Time.now.to_i - 1),
      signing_key: 'lex55-fixture-secret-0123456789abcd', issuer: 'legion-llm', ttl: 60
    )

    [3, nil].each do |version|
      described_class.reset_idempotency_cache!
      Legion::Extensions::Llm::Fleet::TokenValidator.reset_replay_cache!
      downgraded = signed.merge(protocol_version: version, signed_token: token)

      expect do
        described_class.call(envelope: downgraded, registry: registry)
      end.to raise_error(described_class::PolicyError, /protocol_version claim mismatch/)
    end

    expect(callable.dispatched).to be_empty
  end

  it 'executes a genuinely legacy signed v3 claim without a protocol version' do
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
      .with(:fleet, :auth, :require_signed_token, default: true).and_return(true)
    allow(Legion::Crypt).to receive(:cluster_secret).and_return('lex55-fixture-secret-0123456789abcd')
    legacy = envelope.except(:protocol_version)
    token = Legion::Crypt::JWT.issue(
      legacy.merge(aud: 'lex-llm-fleet-worker', nbf: Time.now.to_i - 1),
      signing_key: 'lex55-fixture-secret-0123456789abcd', issuer: 'legion-llm', ttl: 60
    )

    response = described_class.call(envelope: legacy.merge(signed_token: token), registry: registry)

    expect(response.text).to eq('gemma4:hello')
    expect(callable.dispatched).not_to be_empty
  end

  it 'authenticates before rejecting malformed v4 executable controls' do
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
      .with(:fleet, :auth, :require_signed_token, default: true).and_return(true)
    allow(Legion::Extensions::Llm::Fleet::TokenValidator).to receive(:validate!)
      .and_raise(Legion::Extensions::Llm::Fleet::TokenError, 'bad signature')

    malformed = envelope.merge(protocol_version: 4, params: { unknown_control: true })

    expect do
      described_class.call(envelope: malformed, registry: registry)
    end.to raise_error(described_class::PolicyError, /bad signature/)
    expect(Legion::Extensions::Llm::Fleet::TokenValidator).to have_received(:validate!)
    expect(callable.dispatched).to be_empty
  end

  it 'requires registry — the provider-object topology is deleted (W1)' do
    expect { described_class.call(envelope: envelope, registry: nil) }
      .to raise_error(described_class::PolicyError, /requires registry/)
    expect(described_class.method(:call).parameters).to eq([%i[keyreq envelope], %i[keyreq registry]])
  end

  it 'rejects duplicate idempotency keys before executing the callable again (W7)' do
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
      .with(:fleet, :responder, :require_idempotency, default: nil).and_return(true)

    described_class.call(envelope: envelope, registry: registry)

    expect do
      described_class.call(envelope: envelope, registry: registry)
    end.to raise_error(described_class::PolicyError, /duplicate fleet idempotency key/)
  end

  it 'replaces expired idempotency entries while reserving the new attempt' do
    described_class.instance_variable_get(:@idempotency_keys)['idem-expired'] = {
      state: :complete,
      expires_at: Time.now.to_i - 1
    }

    expect { described_class.reserve_idempotency_key!('idem-expired') }.not_to raise_error

    expect do
      described_class.reserve_idempotency_key!('idem-expired')
    end.to raise_error(described_class::PolicyError, /duplicate fleet idempotency key/)
  end

  it 'reserves token replay before dispatch and marks success after (S4)' do
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
      .with(:fleet, :auth, :require_signed_token, default: true).and_return(true)
    allow(Legion::Extensions::Llm::Fleet::TokenValidator).to receive(:validate!).and_return({ jti: 'jti-1' })
    allow(Legion::Extensions::Llm::Fleet::TokenValidator).to receive(:mark_replay!)

    described_class.call(envelope: envelope, registry: registry)

    expect(Legion::Extensions::Llm::Fleet::TokenValidator).to have_received(:mark_replay!).with('jti-1')
  end

  it 'releases reserved replay state when dispatch fails (S4)' do
    failing_callable = Class.new { def chat(*, **) = raise('provider unavailable') }.new
    key2 = instance_key(family: 'vllm', instance: 'h201')
    claim_and_activate(key: key2, callable: failing_callable, coordinator: probe_coordinator(key2), model: 'gemma4')
    failing_envelope = envelope.merge(provider_instance: 'h201',
                                      offering_id: Legion::Extensions::Llm::Inventory::Registry.snapshot
                                                                                               .lanes_for(instance_key: key2).first.lane_id)
    allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
      .with(:fleet, :auth, :require_signed_token, default: true).and_return(true)
    allow(Legion::Extensions::Llm::Fleet::TokenValidator).to receive(:validate!).and_return({ jti: 'jti-2' })
    allow(Legion::Extensions::Llm::Fleet::TokenValidator).to receive(:release_replay!)

    expect do
      described_class.call(envelope: failing_envelope, registry: registry)
    end.to raise_error(RuntimeError, /provider unavailable/)

    expect(Legion::Extensions::Llm::Fleet::TokenValidator).to have_received(:release_replay!).with('jti-2')
  end

  describe 'W5/W4 — params and wire-message contract errors' do
    it 'raises ContractError when params contain :model' do
      bad = envelope.merge(params: { messages: [{ role: 'user', content: 'x' }], model: 'other' })
      expect { described_class.call(envelope: bad, registry: registry) }
        .to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /must not contain model/)
    end

    it 'raises ContractError on a non-Hash wire message' do
      bad = envelope.merge(params: { messages: ['not a message'] })
      expect { described_class.call(envelope: bad, registry: registry) }
        .to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /serialized Canonical::Message/)
    end

    it 'raises ContractError on a missing per-operation param' do
      bad = envelope.merge(params: {})
      expect { described_class.call(envelope: bad, registry: registry) }
        .to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /requires the messages param/)
    end

    it 'raises ContractError on an unknown operation' do
      bad = envelope.merge(operation: 'teleport')
      expect { described_class.call(envelope: bad, registry: registry) }
        .to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /unsupported exact operation/)
    end
  end

  describe 'W6 — fail-closed policy' do
    it 'raises when require_policy is enabled and no policy engine exists' do
      allow(Legion::Extensions::Llm::Fleet::Settings).to receive(:value)
        .with(:fleet, :responder, :require_policy, default: nil).and_return(true)

      expect { described_class.call(envelope: envelope, registry: registry) }
        .to raise_error(described_class::PolicyError, /no policy engine is configured/)
    end
  end
end
