# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      class Connection
        # One request owns its deadline state; adapter callbacks never share it.
        class StreamIdleDeadline
          def initialize(timeout:)
            @timeout = timeout
            reset!
          end

          def reset!
            @last_bytes = 0
            @last_progress_at = monotonic_time
            self
          end

          def call(_user_data, _download_total, downloaded, _upload_total, _uploaded)
            now = monotonic_time
            if downloaded > @last_bytes
              @last_bytes = downloaded
              @last_progress_at = now
            end
            (now - @last_progress_at) > @timeout ? 1 : 0
          end

          private

          def monotonic_time
            ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          end
        end
      end
    end
  end
end
