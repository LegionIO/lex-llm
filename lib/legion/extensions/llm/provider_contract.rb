# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      # Documents the canonical public provider method signatures shared by provider gems.
      module ProviderContract
        REQUIRED_SIGNATURES = {
          chat: [%i[req messages], %i[keyreq model]],
          stream_chat: [%i[req messages], %i[keyreq model]],
          embed: [%i[keyreq text], %i[keyreq model]],
          image: [%i[keyreq prompt], %i[keyreq model]],
          discover_offerings: [%i[key live], %i[key raise_on_unreachable], %i[keyrest filters]],
          health: [%i[key live]],
          count_tokens: [%i[keyreq messages], %i[keyreq model], %i[key params]]
        }.freeze

        # A callable class may declare its own TRANSPORT_OPTIONS Hash, e.g.
        # { chat: [:submit_once], stream_chat: [:submit_once] }. Each exact handle
        # captures the declaration at claim time; inherited declarations do not
        # attest a subclass's custom transport hooks. Only these operations and
        # this option are supported. A declaration attests the entire callable ->
        # Provider -> actual sync/stream hook -> Connection path, not merely a
        # keyword accepted at the callable. Adapters must verify their overrides.
        # submit_once: true is a transport control outside Canonical::Params and
        # provider JSON. Omitted/false preserves configured retries. The existing
        # chat(messages, model:, ...), stream_chat(messages, model:, ..., &),
        # Provider#complete and Connection#post(url, payload, submit_once: false, &)
        # signatures remain supported.

        # H3: the tools half of the dispatch boundary contract. A non-empty
        # `tools:` value must be Hash<name, Canonical::ToolDefinition>; the
        # base funnel enforces it once (08 F2) and non-canonical tool values
        # raise ArgumentError. Renderers consume Canonical::ToolDefinition
        # only (schema access via Canonical::ToolSchema); Hash and legacy
        # Lex::Llm::Tool tolerance is deleted from the contract.
        TOOL_SUPPORT_CONTRACT = <<~DOC
          - chat and stream_chat accept keyword `tools:` (Hash<name, Canonical::ToolDefinition> or nil)
          - the base funnel enforces the tool contract once (08 F2): a non-Hash or
            non-ToolDefinition tool value raises ArgumentError before any rendering
          - Renderers must use Canonical::ToolSchema.extract(tool) for schema access
        DOC

        # H5: the read-path contract, stated as implemented. The two base
        # read paths perform different amounts of transport and say so.
        READ_PATH_CONTRACT = <<~DOC
          - discover_offerings: the base read path serves the SSOT registry
            snapshot for this provider instance — NO transport occurs.
            `live:` and `raise_on_unreachable:` are accepted for signature
            compatibility and have no effect in the base (there is nothing
            that can become unreachable). `filters` select from the snapshot.
          - Provider gems that override either path with a live fetch MUST
            implement `live:` and (for discover_offerings)
            `raise_on_unreachable:` for real — the base guarantees are not
            inherited semantics.
        DOC
      end
    end
  end
end
