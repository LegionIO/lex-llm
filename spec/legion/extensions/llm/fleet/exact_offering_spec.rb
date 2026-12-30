# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/llm/fleet/worker_execution'
require 'legion/extensions/llm/fleet/token_validator'
require 'legion/extensions/llm/fleet/protocol'
require_relative '../../../../support/ssot_registry_helpers'

module Legion
  module Extensions
    module Llm
      module Fleet
        # Test-only anchor aligning this spec's path with its describe target.
        module ExactOffering; end
      end
    end
  end
end

RSpec.describe Legion::Extensions::Llm::Fleet::ExactOffering do
  include SsotRegistryHelpers

  inventory = Legion::Extensions::Llm::Inventory
  errors = inventory::Errors
  worker = Legion::Extensions::Llm::Fleet::WorkerExecution
  protocol = Legion::Extensions::Llm::Fleet::Protocol
  token_validator = Legion::Extensions::Llm::Fleet::TokenValidator

  let(:recording_callable) do
    Class.new do
      attr_reader :calls

      def initialize
        @calls = []
      end

      def disconnect; end

      def chat(messages, model:, **rest)
        @calls << { op: :chat, messages: messages, model: model, rest: rest }
        { content: 'exact-ok' }
      end

      def stream_chat(messages, model:, **rest)
        @calls << { op: :stream_chat, messages: messages, model: model, rest: rest }
        { content: 'stream-exact-ok' }
      end

      def count_tokens(messages:, model:, **rest)
        @calls << { op: :count_tokens, messages: messages, model: model, rest: rest }
        1
      end

      def embed(text:, model:, **rest)
        @calls << { op: :embed, text: text, model: model, rest: rest }
        { content: 'embed-ok' }
      end
    end.new
  end

  let(:key) { instance_key(family: 'vllm', instance: 'h200') }

  before do
    inventory::Registry.reset!
    claim_and_activate(
      key: key, callable: recording_callable, coordinator: probe_coordinator(key),
      supported: %i[chat stream_chat count_tokens]
    )
    allow(worker).to receive_messages(validate_identity!: true, validate_idempotency!: nil)
  end

  # The claim field keeps the name offering_id (D4); its value is the
  # activated inference lane's 5 tuple.
  def offering_id
    Legion::Extensions::Llm::Inventory::Registry.snapshot.lanes_for(instance_key: key).first.lane_id
  end

  def exact_envelope(**overrides)
    {
      execution_contract: Legion::Extensions::Llm::Fleet::Protocol::EXACT_EXECUTION_CONTRACT, offering_id: offering_id,
      provider: 'vllm', provider_instance: 'h200', model: 'gemma4', operation: 'chat',
      params: { messages: [] }
    }.merge(overrides)
  end

  def handle_reference_count
    Legion::Extensions::Llm::Inventory::Registry.snapshot.instance(instance_key: key).callable_handle.reference_count
  end

  describe 'exact dispatch' do
    it 'invokes only the captured callable and releases the lease' do
      worker.call(envelope: exact_envelope, registry: inventory::Registry)
      expect(recording_callable.calls.map { |c| c[:op] }).to eq([:chat])
      expect(handle_reference_count).to eq(0)
    end

    it 'refuses the unshipped submit_once control before any callable acquires or executes' do
      %w[chat stream_chat].each do |operation|
        expect do
          worker.call(envelope: exact_envelope(operation: operation, submit_once: true), registry: inventory::Registry)
        end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /submit_once is not supported/)
      end
      expect(recording_callable.calls).to be_empty
      expect(handle_reference_count).to eq(0)
    end

    it 'preserves known executing-lane revision evidence without inventing an unknown revision' do
      response = Legion::Extensions::Llm::Canonical::Response.build(text: 'ok', routing: { existing: true })
      allow(recording_callable).to receive(:chat).and_return(response)
      ordinary = worker.call(envelope: exact_envelope, registry: inventory::Registry)
      expect(ordinary.routing).not_to have_key(:model_revision)

      revised = recording_callable.class.new
      allow(revised).to receive(:chat).and_return(response)
      revision_key = instance_key(family: 'vllm', instance: 'revision')
      evidence = Legion::Extensions::Llm::Inventory::ValueEvidence.new(status: :known, source: :provider_catalog, value: 'revision-1')
      claim_and_activate(key: revision_key, callable: revised, coordinator: probe_coordinator(revision_key),
                         model_revision_evidence: evidence)
      lane = inventory::Registry.snapshot.lanes_for(instance_key: revision_key).first
      result = worker.call(envelope: exact_envelope(provider_instance: 'revision', offering_id: lane.lane_id), registry: inventory::Registry)
      expect(result.routing).to include(existing: true, model_revision: 'revision-1')
    end

    it 'requires the registry — the provider-object topology is deleted (W1)' do
      expect { worker.call(envelope: exact_envelope, registry: nil) }
        .to raise_error(worker::PolicyError, /requires registry/)
    end

    it 'releases the lease even when the callable raises' do
      allow(recording_callable).to receive(:chat).and_raise(StandardError, 'boom')
      expect { worker.call(envelope: exact_envelope, registry: inventory::Registry) }.to raise_error(StandardError)
      expect(handle_reference_count).to eq(0)
    end

    it 'rejects a mismatched offering_id, model, operation, and absent instance before invocation' do
      foreign = Legion::Extensions::Llm::Inventory::Identity.compose_lane_id(
        tier: :local, provider_family: 'vllm', instance_id: 'elsewhere', type: :inference, model: 'gemma4'
      )
      expect { worker.call(envelope: exact_envelope(offering_id: foreign), registry: inventory::Registry) }
        .to raise_error(errors::ExactOfferingMismatchError)
      expect { worker.call(envelope: exact_envelope(model: 'other'), registry: inventory::Registry) }
        .to raise_error(errors::ExactOfferingMismatchError)
      expect { worker.call(envelope: exact_envelope(operation: 'embed'), registry: inventory::Registry) }
        .to raise_error(errors::ExactOfferingMismatchError)
      expect { worker.call(envelope: exact_envelope(provider_instance: 'absent'), registry: inventory::Registry) }
        .to raise_error(errors::ExactOfferingMismatchError)
      expect(recording_callable.calls).to be_empty
    end

    it 'raises ContractError on duplicate String/Symbol param spellings' do
      expect { worker.call(envelope: exact_envelope(params: { 'messages' => [], :messages => [] }), registry: inventory::Registry) }
        .to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /duplicate param spelling/)
    end

    it 'raises ContractError on a params-supplied model (envelope model is the only model)' do
      expect { worker.call(envelope: exact_envelope(params: { messages: [], model: 'x' }), registry: inventory::Registry) }
        .to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /must not contain model/)
    end

    it 'raises ContractError on a missing required operation param' do
      expect { worker.call(envelope: exact_envelope(params: {}), registry: inventory::Registry) }
        .to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /requires the messages param/)
    end

    it 'passes an explicit empty messages array and forwards unknown kwargs' do
      worker.call(envelope: exact_envelope(params: { messages: [], temperature: 0.2 }), registry: inventory::Registry)
      call = recording_callable.calls.first
      expect(call[:messages]).to eq([])
      expect(call[:rest]).to eq(temperature: 0.2)
    end

    it 'rehydrates JSON-round-tripped messages before every message operation' do
      content = [
        Legion::Extensions::Llm::Canonical::ContentBlock.text('compare', cache_control: { type: 'ephemeral' }),
        Legion::Extensions::Llm::Canonical::ContentBlock.image(data: 'AAA=', media_type: 'image/png', detail: 'high'),
        Legion::Extensions::Llm::Canonical::ContentBlock.image(
          data: 'https://example.org/image.png', media_type: nil, source_type: :url, detail: 'low'
        )
      ]
      raw_messages = [
        { role: 'system', content: 'follow the rules' },
        {
          role: 'assistant', content: '',
          tool_calls: [{ id: 'call-1', name: 'lookup', arguments: { query: 'status' } }]
        },
        { role: 'tool', tool_call_id: 'call-1', content: 'clean' },
        Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: content)
      ]

      %w[chat stream_chat count_tokens].each do |operation|
        wire_envelope = Legion::JSON.load(Legion::JSON.dump(exact_envelope(operation: operation, params: { messages: raw_messages })))
        worker.call(envelope: wire_envelope, registry: inventory::Registry)
      end

      expect(recording_callable.calls.map { |call| call[:op] }).to eq(%i[chat stream_chat count_tokens])
      recording_callable.calls.each do |call|
        expect(call[:messages]).to all(be_a(Legion::Extensions::Llm::Canonical::Message))
        expect(call[:messages].map(&:role)).to eq(%i[system assistant tool user])
        expect(call[:messages][1].tool_calls.first.name).to eq('lookup')
        expect(call[:messages][2].tool_call_id).to eq('call-1')
        expect(call[:messages][3].content).to all(be_a(Legion::Extensions::Llm::Canonical::ContentBlock))
        expect(call[:messages][3].content).to eq(content)
      end
    end

    it 'rehydrates tools and controls for token counting through the same canonical constructors' do
      params = {
        messages: [], tools: { lookup: { name: 'lookup', parameters: { type: 'object', properties: {} } } },
        thinking: { enabled: true, effort: 'high' }, params: { max_tokens: 512, temperature: 0.2 }
      }
      wire = Legion::JSON.load(Legion::JSON.dump(exact_envelope(operation: 'count_tokens', params: params)))

      worker.call(envelope: wire, registry: inventory::Registry)

      controls = recording_callable.calls.first[:rest]
      expect(controls[:tools][:lookup]).to be_a(Legion::Extensions::Llm::Canonical::ToolDefinition)
      expect(controls[:thinking]).to eq(Legion::Extensions::Llm::Canonical::Thinking::Config.build(effort: 'high'))
      expect(controls[:params]).to eq(Legion::Extensions::Llm::Canonical::Params.build(max_tokens: 512, temperature: 0.2))
      expect(handle_reference_count).to eq(0)
    end

    it 'preserves canonical control instances already present at the fleet boundary' do
      tool = Legion::Extensions::Llm::Canonical::ToolDefinition.build(name: 'lookup')
      thinking = Legion::Extensions::Llm::Canonical::Thinking::Config.build(enabled: false)
      params = Legion::Extensions::Llm::Canonical::Params.build(max_tokens: 512)

      worker.call(envelope: exact_envelope(params: { messages: [], tools: { lookup: tool }, thinking: thinking, params: params }),
                  registry: inventory::Registry)

      controls = recording_callable.calls.first[:rest]
      expect(controls[:tools][:lookup]).to equal(tool)
      expect(controls[:thinking]).to equal(thinking)
      expect(controls[:params]).to equal(params)
    end

    it 'preserves embedding-specific params instead of coercing them into chat sampling controls' do
      embedding_key = instance_key(family: 'vllm', instance: 'embedding')
      claim_and_activate(key: embedding_key, callable: recording_callable, coordinator: probe_coordinator(embedding_key),
                         supported: [:embed])
      params = { encoding_format: 'base64', dimensions: 64 }
      envelope = exact_envelope(
        provider_instance: 'embedding', operation: 'embed',
        offering_id: inventory::Registry.snapshot.lanes_for(instance_key: embedding_key).first.lane_id,
        params: { text: 'hello', params: params }
      )

      worker.call(envelope: envelope, registry: inventory::Registry)

      expect(recording_callable.calls.first[:rest][:params]).to equal(params)
    end
  end

  describe 'TokenValidator exact signed claims' do
    it 'requires both exact scalar claims to be signed and to match when the marker is present' do
      envelope = { execution_contract: protocol::EXACT_EXECUTION_CONTRACT, offering_id: offering_id }
      good = { execution_contract: protocol::EXACT_EXECUTION_CONTRACT, offering_id: offering_id }
      expect { token_validator.validate_exact_execution_claims!(good, envelope) }.not_to raise_error

      missing = { execution_contract: protocol::EXACT_EXECUTION_CONTRACT }
      expect { token_validator.validate_exact_execution_claims!(missing, envelope) }
        .to raise_error(Legion::Extensions::Llm::Fleet::TokenError)

      mismatched = { execution_contract: protocol::EXACT_EXECUTION_CONTRACT, offering_id: 'local:other:other:inference:other' }
      expect { token_validator.validate_exact_execution_claims!(mismatched, envelope) }
        .to raise_error(Legion::Extensions::Llm::Fleet::TokenError)
    end

    it 'verifies unconditionally — the marker-absence branch is deleted (S3)' do
      expect { token_validator.validate_exact_execution_claims!({}, { operation: 'chat' }) }
        .to raise_error(Legion::Extensions::Llm::Fleet::TokenError, /missing signed execution_contract/)
    end
  end
end
