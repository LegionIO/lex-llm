# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      module Fleet
        # Split provider keywords from sampling controls at the callable boundary.
        module CallableParams
          private

          def completion_kwargs(**options)
            named, params = split_fleet_kwargs(options: options, named_keys: %i[tools schema thinking tool_prefs headers])
            named.merge(params: Legion::Extensions::Llm::Canonical::Request.normalize_params!(params, self.class.name))
          end

          def split_fleet_kwargs(options:, named_keys: [], **)
            extra = options.except(:params, *named_keys)
            params = options[:params]
            params = params.to_h.merge(extra) unless extra.empty? && params.is_a?(Legion::Extensions::Llm::Canonical::Params)
            [options.slice(*named_keys), params]
          end
        end
      end
    end
  end
end
