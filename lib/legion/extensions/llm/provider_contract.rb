# frozen_string_literal: true

require_relative 'errors/unsupported_execution_feature'
module Legion
  module Extensions
    module Llm
      # Documents the canonical public provider method signatures shared by provider gems.
      module ProviderContract
        extend Legion::Logging::Helper

        RESPONSE_FORMAT_FEATURE = 'canonical_response_format.v1'
        EXECUTION_FEATURES = [RESPONSE_FORMAT_FEATURE].freeze

        # A concrete implementation must opt in itself. Inherited support and
        # operator capability overrides cannot make an old renderer compatible.
        def self.execution_features(callable:, **)
          target = callable.is_a?(::Method) ? callable.receiver : callable
          owner = target.is_a?(::Module) ? target : target.class
          features = if owner.const_defined?(:EXECUTION_FEATURES, false)
                       owner.const_get(:EXECUTION_FEATURES, false)
                     elsif owner.respond_to?(:execution_features) && owner.method(:execution_features).owner == owner.singleton_class
                       owner.execution_features
                     elsif target.respond_to?(:execution_features) &&
                           [target.singleton_class, owner].include?(target.method(:execution_features).owner)
                       target.execution_features
                     else
                       []
                     end
          raise Legion::Extensions::Llm::Errors::UnsupportedExecutionFeature unless features.is_a?(::Array) && features.all?(::String)

          features.map { |feature| feature.dup.freeze }.uniq.freeze
        end

        def self.require_features!(callable:, required_features:, **) # rubocop:disable Naming/PredicateMethod -- raises on unsupported features
          unless required_features.is_a?(::Array) && required_features.all? { |feature| EXECUTION_FEATURES.include?(feature) }
            raise Legion::Extensions::Llm::Errors::UnsupportedExecutionFeature
          end

          missing = required_features - execution_features(callable:)
          raise Legion::Extensions::Llm::Errors::UnsupportedExecutionFeature unless missing.empty?

          true
        end
        REQUIRED_SIGNATURES = {
          chat: [%i[req messages], %i[keyreq model]],
          stream_chat: [%i[req messages], %i[keyreq model]],
          embed: [%i[keyreq text], %i[keyreq model]],
          image: [%i[keyreq prompt], %i[keyreq model]],
          discover_offerings: [%i[key live], %i[key raise_on_unreachable], %i[keyrest filters]],
          health: [%i[key live]],
          count_tokens: [%i[keyreq messages], %i[keyreq model], %i[key params]]
        }.freeze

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
