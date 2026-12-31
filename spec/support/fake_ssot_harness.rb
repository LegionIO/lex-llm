# frozen_string_literal: true

require 'legion/extensions/llm/inventory/records'
require 'legion/extensions/llm/inventory/evidence'
require 'legion/extensions/llm/routing/provider_outcome'
require 'legion/extensions/llm/taxonomies'

module SpecSupport
  # A distinct fake provider callable. Records inference calls and readiness
  # probes separately so the conformance examples can prove that safe readiness
  # performs no inference.
  class FakeSsotCallable
    attr_reader :inference_calls, :readiness_probes, :disconnects

    def initialize
      @inference_calls = 0
      @readiness_probes = 0
      @disconnects = 0
    end

    def disconnect
      @disconnects += 1
    end

    # Non-inference control-plane readiness (e.g. a model-list/status call).
    def control_plane_ready?
      @readiness_probes += 1
      true
    end

    # L11: the fake mimics the 0.8.0 callable contract — chat returns a
    # Canonical::Response (the raw-Hash return violated the contract the
    # harness impersonates; conformance B2 asserts exactly this shape).
    def chat(messages, model:, **rest)
      @inference_calls += 1
      Legion::Extensions::Llm::Canonical::Response.build(
        text: "fake chat #{model} #{messages.size} #{rest.size}", model: model, stop_reason: :end_turn
      )
    end

    # Runtime error normalization on the provider callable itself, mirroring the
    # conservative Provider#normalize_dispatch_error base contract. Raw 503/529,
    # ServiceUnavailableError, ServerError, and unknown errors return
    # :provider_error, never :instance_unavailable. The reason is the bounded
    # exception class name only.
    def normalize_dispatch_error(error:)
      Legion::Extensions::Llm::Routing::ProviderOutcome.normalize(error: error)
    end
  end

  # Phase 1 fake implementation of the shared SSOT v3 provider-harness interface
  # consumed by 'an SSOT v3 provider adapter'. See phase-1-lex-llm-additive.md
  # Task 12.
  class FakeSsotHarness
    def provider_family
      :vllm
    end

    def instance_configs
      [{ instance_id: 'h200', model: 'gemma4' }, { instance_id: 'helios1', model: 'gemma4' }].freeze
    end

    def instance_id(instance_config:)
      instance_config.fetch(:instance_id)
    end

    def build_callable(instance_config:)
      _ = instance_config
      FakeSsotCallable.new
    end

    def build_offering_drafts(instance_config:, callable:, tier: :local)
      _ = callable
      [offering_draft(instance_config.fetch(:model), tier)].freeze
    end

    def safe_readiness(instance_config:, callable:)
      _ = instance_config
      callable.control_plane_ready?
      Legion::Extensions::Llm::Inventory::ReadinessResult.new(ready: true, reason: 'control-plane model list ok')
    end

    def inference_call_count(callable:)
      callable.inference_calls
    end

    def normalize_dispatch_error(error:)
      Legion::Extensions::Llm::Routing::ProviderOutcome.normalize(error: error)
    end

    def instance_unavailable_error
      Legion::Extensions::Llm::Routing::ProviderOutcome.new(kind: :instance_unavailable, reason: 'explicit instance unavailable')
    end

    def overloaded_error
      Legion::Extensions::Llm::Routing::ProviderOutcome.new(kind: :overloaded, reason: 'explicit overload')
    end

    def model_not_ready_error
      Legion::Extensions::Llm::Routing::ProviderOutcome.new(kind: :model_not_ready, reason: 'explicit model not ready')
    end

    private

    def offering_draft(model, tier)
      Legion::Extensions::Llm::Inventory::OfferingDraft.new(
        provider_native_key: model, model: model, tier: tier, operation_evidence: operation_evidence,
        context_evidence: unknown_value, max_output_evidence: unknown_value,
        embedding_dimensions_evidence: unknown_value, model_revision_evidence: unknown_value,
        tokenizer_evidence: unknown_value, publication_source: :provider_catalog
      )
    end

    def operation_evidence
      Legion::Extensions::Llm::Taxonomies::OPERATIONS.to_h do |op|
        status, source = op == :chat ? %i[supported provider_implementation] : %i[unknown absent]
        [op, Legion::Extensions::Llm::Inventory::OperationEvidence.new(operation: op, status: status, source: source)]
      end
    end

    def unknown_value
      Legion::Extensions::Llm::Inventory::ValueEvidence.new(status: :unknown, source: :absent)
    end
  end
end
