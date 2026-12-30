# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      class Connection
        # Installs the request-local libcurl idle deadline callback.
        class Typhoeus < Faraday::Adapter::Typhoeus
          private

          def configure_timeout(request, env)
            super
            return unless env[:request].on_data && env[:request].context&.[](:llm_stream_idle_callback)

            request.options.delete(:timeout)
            request.options.delete(:timeout_ms)
          end

          def typhoeus_request(env)
            super.tap do |request|
              callback = env[:request].context&.[](:llm_stream_idle_callback)
              if callback
                # Faraday retries reuse the request env; each native transfer
                # still receives a fresh idle window and byte counter.
                env[:request].context[:llm_stream_idle_deadline].reset!
                request.options[:noprogress] = 0
                request.options[:xferinfofunction] = callback
              end
            end
          end
        end
      end
    end
  end
end
