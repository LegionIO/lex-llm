# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/llm/fleet/worker_execution'
require 'legion/extensions/llm/fleet/provider_responder'
require 'legion/transport'
require 'legion/crypt'
require 'support/ssot_registry_helpers'

RSpec.describe 'Fleet submit_once transport control' do # rubocop:disable RSpec/DescribeClass
  include SsotRegistryHelpers

  def key = instance_key(family: 'fleet_once', instance: 'primary')

  let(:transport_options) { { chat: [:submit_once], stream_chat: [:submit_once] } }

  let(:provider) do
    klass = Class.new(Legion::Extensions::Llm::Provider) do
      include Legion::Extensions::Llm::Provider::OpenAICompatible

      def self.slug = 'fleet_once'
      def api_base = 'https://provider.example'
    end
    klass.const_set(:TRANSPORT_OPTIONS, transport_options)
    klass.new(Legion::Extensions::Llm.config)
  end

  let(:messages) { [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'Once.')] }
  let(:captured) { [] }
  let(:stubs) do
    Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post('/v1/chat/completions') do |env|
        captured << { payload: Legion::JSON.load(env.body) }
        body = { model: 'deployment', choices: [{ message: { role: 'assistant', content: 'done' }, finish_reason: 'stop' }] }
        [200, { 'content-type' => 'application/json' }, Legion::JSON.dump(body)]
      end
    end
  end

  around do |example|
    original = Legion::Settings[:extensions]
    Legion::Settings.loader.settings[:extensions] = Legion::Extensions::Llm::Utils.deep_merge(
      original || {}, { llm: { fleet: { responder: { require_auth: true, require_policy: false, require_idempotency: true } } } }
    )
    example.run
  ensure
    Legion::Settings.loader.settings[:extensions] = original
    Legion::Extensions::Llm::Inventory::Registry.reset!
  end

  before do
    Legion::Extensions::Llm::Inventory::Registry.reset!
    Legion::Extensions::Llm::Fleet::TokenValidator.reset_replay_cache!
    Legion::Extensions::Llm::Fleet::WorkerExecution.reset_idempotency_cache!
    allow(Legion::Crypt).to receive(:cluster_secret).and_return('fleet-test-signing-key')
    claim_and_activate(key: key, callable: provider, coordinator: probe_coordinator(key),
                       model: 'deployment', supported: %i[chat stream_chat])
    provider.connection.connection.builder.adapter :test, stubs
  end

  describe 'FleetEnvelope#submit_once?' do
    it 'returns true only when the wire value is exactly true' do
      envelope_true = Legion::Extensions::Llm::Fleet::FleetEnvelope.new(data: { submit_once: true })
      envelope_false = Legion::Extensions::Llm::Fleet::FleetEnvelope.new(data: { submit_once: false })
      envelope_absent = Legion::Extensions::Llm::Fleet::FleetEnvelope.new(data: {})
      envelope_string = Legion::Extensions::Llm::Fleet::FleetEnvelope.new(data: { submit_once: 'true' })

      expect(envelope_true.submit_once?).to be(true)
      expect(envelope_false.submit_once?).to be(false)
      expect(envelope_absent.submit_once?).to be(false)
      expect(envelope_string.submit_once?).to be(false)
    end
  end

  describe 'WorkerExecution propagates submit_once to callable' do
    it 'passes submit_once: true through to the provider without reaching the wire payload' do
      wire = wire_envelope(operation: :chat, submit_once: true)
      response = Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: sign_envelope(wire), registry: registry)

      expect(response.text).to eq('done')
      expect(captured.size).to eq(1)
      expect(captured.first[:payload]).not_to have_key(:submit_once)
      expect(captured.first[:payload]).not_to have_key('submit_once')
    end

    it 'does not inject submit_once when envelope omits it' do
      wire = wire_envelope(operation: :chat, submit_once: false)
      response = Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: sign_envelope(wire), registry: registry)

      expect(response.text).to eq('done')
    end

    it 'refuses submit_once on embed before invoking an unrelated operation' do
      embed_callable = Class.new do
        def chat(_messages, model:, **_rest)
          Legion::Extensions::Llm::Canonical::Response.build(text: 'ok', model: model, stop_reason: :end_turn)
        end

        def embed(text:, model:, **rest) # rubocop:disable Lint/UnusedMethodArgument
          raise ArgumentError, "unexpected submit_once in embed: #{rest.inspect}" if rest.key?(:submit_once)

          { embedding: [0.1, 0.2] }
        end
      end.new

      embed_key = instance_key(family: 'fleet_once', instance: 'embed_node')
      claim_and_activate(key: embed_key, callable: embed_callable, coordinator: probe_coordinator(embed_key),
                         model: 'deployment', supported: %i[chat embed])

      embed_wire = {
        provider: embed_key.provider_family, provider_instance: embed_key.instance_id,
        model: 'deployment', operation: :embed, submit_once: true,
        offering_id: registry.snapshot.lanes_for(instance_key: embed_key)
                             .find { |l| l.operation == :embed }.lane_id,
        params: { text: 'hello world' }
      }
      embed_wire = Legion::JSON.load(Legion::JSON.dump(embed_wire))

      allow(embed_callable).to receive(:embed).and_call_original
      expect do
        Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: sign_envelope(embed_wire), registry: registry)
      end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /does not support submit_once/)
      expect(embed_callable).not_to have_received(:embed)
      expect(captured).to be_empty
    end
  end

  describe 'exact support and native controls' do
    it 'refuses an undeclared chat binding before HTTP and permits an ordinary issuer' do
      unsupported_key = instance_key(family: 'fleet_once', instance: 'unsupported')
      undeclared = Class.new(provider.class).new(Legion::Extensions::Llm.config)
      undeclared.connection.connection.builder.adapter :test, stubs
      claim_and_activate(key: unsupported_key, callable: undeclared, coordinator: probe_coordinator(unsupported_key),
                         model: 'deployment', supported: %i[chat])
      wire = wire_envelope(operation: :chat).except(:signed_token).merge(
        provider_instance: unsupported_key.instance_id,
        offering_id: registry.snapshot.lanes_for(instance_key: unsupported_key).first.lane_id
      )
      expect do
        Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: sign_envelope(wire.merge(submit_once: true)), registry: registry)
      end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError)
      expect(captured).to be_empty
      response = Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: sign_envelope(wire), registry: registry)
      expect(response.text).to eq('done')
    end

    it 'retains configured policy refusal before submission' do
      Legion::Settings.loader.settings[:extensions][:llm][:fleet][:responder][:require_policy] = true
      expect do
        Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: wire_envelope(operation: :chat, submit_once: true), registry: registry)
      end.to raise_error(Legion::Extensions::Llm::Fleet::WorkerExecution::PolicyError, /no policy engine/)
      expect(captured).to be_empty
    end

    [false, nil].each do |changed|
      it "rejects changing signed true to #{changed.inspect} before HTTP" do
        wire = wire_envelope(operation: :chat, submit_once: true).merge(submit_once: changed)
        expect do
          Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: wire, registry: registry)
        end.to raise_error(Legion::Extensions::Llm::Fleet::WorkerExecution::PolicyError, /submit_once claim mismatch/)
        expect(captured).to be_empty
      end
    end
  end

  describe 'WorkerExecution enriches routing[:model_revision] from lane evidence' do
    it 'attaches known model_revision_evidence to the response routing' do
      known_revision = Legion::Extensions::Llm::Inventory::ValueEvidence.new(
        status: :known, source: :provider_catalog, value: 'sha256:abc123def456'
      )
      revision_callable = Class.new do
        def chat(_messages, model:, **_rest)
          Legion::Extensions::Llm::Canonical::Response.build(
            text: 'revised', model: model, stop_reason: :end_turn, routing: { existing: true }
          )
        end
      end.new

      rev_key = instance_key(family: 'fleet_once', instance: 'rev_node')
      drafts = [
        Legion::Extensions::Llm::Inventory::OfferingDraft.new(
          provider_native_key: 'deployment', model: 'deployment', tier: :local,
          operation_evidence: operation_evidence(supported: %i[chat]),
          context_evidence: unknown_value, max_output_evidence: unknown_value,
          embedding_dimensions_evidence: unknown_value,
          model_revision_evidence: known_revision,
          tokenizer_evidence: unknown_value, publication_source: :provider_catalog
        )
      ]
      token = registry.claim_instance(instance_key: rev_key, callable: revision_callable, probe_request_handle: probe_coordinator(rev_key))
      probe = registry.readiness_probe_started(instance_key: rev_key, publisher_token: token)
      registry.activate_instance_snapshot(
        publisher_token: token, instance_key: rev_key, offerings: drafts, sequence: 0, probe_token: probe
      )

      wire = {
        provider: rev_key.provider_family, provider_instance: rev_key.instance_id,
        model: 'deployment', operation: :chat,
        offering_id: registry.snapshot.lanes_for(instance_key: rev_key).first.lane_id,
        params: { messages: messages }
      }
      wire = Legion::JSON.load(Legion::JSON.dump(wire))

      response = Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: sign_envelope(wire), registry: registry)

      expect(response.routing[:model_revision]).to eq('sha256:abc123def456')
      expect(response.routing[:existing]).to be(true)
    end

    it 'does not attach model_revision when evidence is unknown' do
      wire = wire_envelope(operation: :chat)
      response = Legion::Extensions::Llm::Fleet::WorkerExecution.call(envelope: sign_envelope(wire), registry: registry)

      expect(response.routing).not_to have_key(:model_revision)
    end
  end

  describe 'ProviderResponder marks submit_once errors as non-retryable' do
    it 'keeps a real authenticated lost reply to one POST without requeue' do
      publications = capture_fleet_publications
      channel = instance_double(Bunny::Channel, reject: true, ack: true)
      delivery = instance_double(Bunny::DeliveryInfo, channel: channel, delivery_tag: 44)
      provider.connection.connection.builder.adapter(:test, Faraday::Adapter::Test::Stubs.new do |stub|
        stub.post('/v1/chat/completions') do |env|
          captured << env.body
          raise Faraday::TimeoutError, 'reply lost after submission'
        end
      end)
      expect do
        Legion::Extensions::Llm::Fleet::ProviderResponder.call(
          payload: full_fleet_payload(submit_once: true), provider_family: key.provider_family,
          registry: registry, delivery: delivery
        )
      end.to raise_error(Faraday::TimeoutError)
      expect(captured.size).to eq(1)
      expect(publications.last).to include(retryable: false)
      expect(channel).to have_received(:reject).with(44, false)
    end

    context 'with an unsupported exact chat binding' do
      let(:transport_options) { {} }

      it 'publishes a nonretryable contract error without HTTP' do
        publications = capture_fleet_publications
        expect do
          Legion::Extensions::Llm::Fleet::ProviderResponder.call(
            payload: full_fleet_payload(submit_once: true), provider_family: key.provider_family, registry: registry
          )
        end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError)
        expect(captured).to be_empty
        expect(publications.last).to include(retryable: false)
      end
    end

    it 'publishes retryable: false when submit_once is true even for transient errors' do
      publications = capture_fleet_publications
      channel = instance_double(Bunny::Channel, reject: true, ack: true)
      delivery = instance_double(Bunny::DeliveryInfo, channel: channel, delivery_tag: 42)

      allow(Legion::Extensions::Llm::Fleet::WorkerExecution).to receive(:call)
        .and_raise(Faraday::TimeoutError, 'simulated timeout')

      expect do
        Legion::Extensions::Llm::Fleet::ProviderResponder.call(
          payload: full_fleet_payload(submit_once: true),
          provider_family: key.provider_family,
          registry: registry,
          delivery: delivery
        )
      end.to raise_error(Faraday::TimeoutError)

      expect(publications.size).to eq(1)
      expect(publications.first).to include(retryable: false)
      expect(channel).to have_received(:reject).with(42, false)
    end

    it 'publishes retryable: true for the same error when submit_once is absent' do
      publications = capture_fleet_publications
      channel = instance_double(Bunny::Channel, reject: true, ack: true)
      delivery = instance_double(Bunny::DeliveryInfo, channel: channel, delivery_tag: 43)

      allow(Legion::Extensions::Llm::Fleet::WorkerExecution).to receive(:call)
        .and_raise(Faraday::TimeoutError, 'simulated timeout')

      expect do
        Legion::Extensions::Llm::Fleet::ProviderResponder.call(
          payload: full_fleet_payload(submit_once: false),
          provider_family: key.provider_family,
          registry: registry,
          delivery: delivery
        )
      end.to raise_error(Faraday::TimeoutError)

      expect(publications.size).to eq(1)
      expect(publications.first).to include(retryable: true)
      expect(channel).to have_received(:reject).with(43, true)
    end
  end

  def wire_envelope(operation:, submit_once: false)
    base = {
      provider: key.provider_family, provider_instance: key.instance_id,
      model: 'deployment', operation: operation,
      offering_id: registry.snapshot.lanes_for(instance_key: key).first.lane_id,
      params: { messages: messages }
    }
    base[:submit_once] = true if submit_once
    sign_envelope(Legion::JSON.load(Legion::JSON.dump(base)))
  end

  def sign_envelope(wire)
    return wire if wire[:signed_token]

    wire = {
      request_id: 'request-once', correlation_id: 'correlation-once', idempotency_key: 'idempotency-once',
      reply_to: 'reply.queue', timeout_seconds: 30, expires_at: (Time.now.utc + 60).iso8601,
      execution_contract: Legion::Extensions::Llm::Fleet::Protocol::EXACT_EXECUTION_CONTRACT
    }.merge(wire)
    claims = wire.merge(aud: 'lex-llm-fleet-worker', nbf: Time.now.to_i - 1)
    wire.merge(signed_token: Legion::Crypt::JWT.issue(
      claims, signing_key: 'fleet-test-signing-key', algorithm: 'HS256', ttl: 60, issuer: 'legion-llm'
    ))
  end

  def full_fleet_payload(submit_once:)
    protocol = Legion::Extensions::Llm::Fleet::Protocol
    base = wire_envelope(operation: :chat, submit_once: submit_once).except(:signed_token).merge(
      request_id: "req-so-#{submit_once}", correlation_id: 'corr-so', idempotency_key: "idem-so-#{submit_once}",
      reply_to: 'reply.queue', message_context: {}, caller: {}, trace_context: {},
      timeout_seconds: 30, expires_at: (Time.now.utc + 30).iso8601,
      protocol_version: protocol::VERSION,
      execution_contract: protocol::EXACT_EXECUTION_CONTRACT
    )
    Legion::JSON.dump(sign_envelope(base))
  end

  def capture_fleet_publications
    publications = []
    [Legion::Extensions::Llm::Transport::Messages::FleetError,
     Legion::Extensions::Llm::Transport::Messages::FleetResponse].each do |message_class|
      allow(message_class).to receive(:new).and_wrap_original do |constructor, **options|
        constructor.call(**options).tap do |message|
          allow(message).to receive(:publish) { publications << Legion::JSON.load(Legion::JSON.dump(message.message)) }
        end
      end
    end
    publications
  end
end
