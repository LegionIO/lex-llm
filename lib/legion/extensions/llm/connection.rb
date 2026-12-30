# frozen_string_literal: true

module Legion
  module Extensions
    module Llm
      # Connection class for managing API connections to various providers.
      class Connection
        include Legion::Logging::Helper

        attr_reader :provider, :connection, :config

        # One request owns its deadline state; adapter callbacks never share it.
        class StreamIdleDeadline
          def initialize(timeout:, clock:)
            @timeout = timeout
            @clock = clock
            reset!
          end

          def reset!
            @last_bytes = 0
            @last_progress_at = @clock.call
            self
          end

          def call(_user_data, _download_total, downloaded, _upload_total, _uploaded)
            now = @clock.call
            if downloaded > @last_bytes
              @last_bytes = downloaded
              @last_progress_at = now
            end
            (now - @last_progress_at) > @timeout ? 1 : 0
          end
        end

        class << self
          include Legion::Logging::Helper

          def basic(&)
            logger = faraday_logger_for(Legion::Extensions::Llm.config, log)
            Faraday.new do |f|
              f.response :logger,
                         logger,
                         bodies: false,
                         errors: true,
                         headers: false,
                         log_level: :debug
              f.response :raise_error
              yield f if block_given?
            end
          end
        end

        # One Faraday logger resolution (10 U9): the configured logger when
        # present, else the caller's fallback log.
        def self.faraday_logger_for(config_source, fallback_log)
          return config_source.logger if config_source.respond_to?(:logger) && config_source.logger

          fallback_log
        end

        def initialize(provider, config)
          @provider = provider
          @config = config

          @connection ||= Faraday.new(provider.api_base) do |faraday|
            faraday.ssl.verify = Legion::Settings.dig(:extensions, :llm, :ssl, :verify) == true
            setup_timeout(faraday)
            setup_logging(faraday)
            setup_retry(faraday)
            setup_middleware(faraday)
            setup_http_proxy(faraday)
          end
        end

        def post(url, payload, submit_once: false, &)
          @connection.post url, payload do |req|
            req.headers.merge! @provider.headers if @provider.respond_to?(:headers)
            yield req if block_given?
            req.options.context = (req.options.context || {}).merge(llm_submit_once: true) if submit_once == true
            setup_stream_timeout(req)
          end
        end

        def get(url, &)
          @connection.get url do |req|
            req.headers.merge! @provider.headers if @provider.respond_to?(:headers)
            yield req if block_given?
            setup_stream_timeout(req)
          end
        end

        def close
          return unless @connection

          @connection.close if @connection.respond_to?(:close)
          @connection = nil
        end

        def instance_variables
          super - %i[@config @connection]
        end

        private

        def setup_timeout(faraday)
          faraday.options.timeout = @config.request_timeout
          faraday.options.open_timeout = @config.open_timeout
        end

        def setup_stream_timeout(request)
          return unless request.options.on_data

          idle_timeout = @config.stream_idle_timeout
          raise ArgumentError, 'stream_idle_timeout must be a positive finite number' unless idle_timeout.is_a?(Numeric) && idle_timeout.positive? && idle_timeout.finite?

          # Net::HTTP bounds each read; libcurl receives the same request-local
          # maximum-gap policy through its progress callback. Neither adapter
          # receives a total-transfer deadline for a streaming request.
          request.options.write_timeout ||= request.options.timeout
          request.options.timeout = nil
          request.options.read_timeout = idle_timeout
          deadline = Legion::Extensions::Llm::Connection::StreamIdleDeadline.new(timeout: idle_timeout, clock: method(:monotonic_time))
          request.options.context = (request.options.context || {}).merge(
            llm_stream_idle_deadline: deadline, llm_stream_idle_callback: deadline.method(:call).to_proc
          )
        end

        def monotonic_time
          ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        end

        def setup_logging(faraday)
          logger = self.class.faraday_logger_for(config, log)
          # Enable request body logging when the logger is at DEBUG level,
          # or when explicitly enabled via fleet request_payload setting.
          request_payload = Legion::Extensions::Llm.default_settings.dig(:fleet, :request, :logger, :request_payload)
          bodies_enabled = request_payload == true || debug_logger?(logger)
          faraday.response :logger,
                           logger,
                           bodies: bodies_enabled,
                           errors: false,
                           headers: false,
                           log_level: :debug do |logger|
            logger.filter(logging_regexp('Bearer [A-Za-z0-9._\\-]+'), 'Bearer [REDACTED]')
            logger.filter(logging_regexp('[A-Za-z0-9+/=]{100,}'), '[BASE64 DATA]')
            logger.filter(logging_regexp('[-\\d.e,\\s]{100,}'), '[EMBEDDINGS ARRAY]')
          end
        end

        def debug_logger?(logger)
          return logger.debug? if logger.respond_to?(:debug?)
          return logger.level.to_i <= Logger::DEBUG if logger.respond_to?(:level)

          false
        end

        def logging_regexp(pattern)
          return Regexp.new(pattern) if @config.log_regexp_timeout.nil? || !Regexp.respond_to?(:timeout)

          Regexp.new(pattern, timeout: @config.log_regexp_timeout)
        end

        def setup_retry(faraday)
          faraday.request :retry, {
            max: @config.max_retries,
            interval: @config.retry_interval,
            interval_randomness: @config.retry_interval_randomness,
            backoff_factor: @config.retry_backoff_factor,
            # Faraday's method allowlist bypasses retry_if, so every retry must
            # pass the request-local gate. Shared connections retain no policy.
            methods: [],
            retry_if: lambda { |env, _error|
              env.request.context&.fetch(:llm_submit_once, false) != true &&
                (env.method == :post || Faraday::Retry::Middleware::IDEMPOTENT_METHODS.include?(env.method))
            },
            exceptions: retry_exceptions
          }
        end

        def setup_middleware(faraday)
          faraday.request :multipart
          faraday.request :json
          faraday.response :json, parser_options: {
            decoder: [->(body, *) { Legion::JSON.parse(body, symbolize_names: false) }, :call]
          }
          # Prefer typhoeus (libcurl) over net_http to avoid Ruby 4.0 + net-http-0.9.1 SSL issues
          begin
            require 'faraday/typhoeus'
            require 'legion/extensions/llm/connection/typhoeus'
            faraday.adapter Legion::Extensions::Llm::Connection::Typhoeus
          rescue LoadError => e
            log.debug { "libcurl adapter unavailable; using net-http: #{e.message}" }
            faraday.adapter :net_http
          end
          faraday.use :llm_errors, provider: @provider
        end

        def setup_http_proxy(faraday)
          return unless @config.http_proxy

          faraday.proxy = @config.http_proxy
        end

        def retry_exceptions
          [
            Errno::ETIMEDOUT,
            Timeout::Error,
            Faraday::TimeoutError,
            Faraday::ConnectionFailed,
            Faraday::SSLError,
            Faraday::RetriableResponse,
            Legion::Extensions::Llm::RateLimitError,
            Legion::Extensions::Llm::ServerError,
            Legion::Extensions::Llm::ServiceUnavailableError,
            Legion::Extensions::Llm::OverloadedError
          ]
        end
      end
    end
  end
end
