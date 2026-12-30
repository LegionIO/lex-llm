# frozen_string_literal: true

require 'spec_helper'
require 'faraday/net_http'

RSpec.describe Legion::Extensions::Llm::Connection do
  describe 'retry behavior' do
    let(:provider) do
      instance_double(
        Legion::Extensions::Llm::Provider,
        api_base: 'https://example.com',
        configured?: true,
        headers: {}
      )
    end

    let(:config) do
      instance_double(
        Legion::Extensions::Llm::Configuration,
        request_timeout: 30,
        open_timeout: 5,
        stream_idle_timeout: 300,
        max_retries: 3,
        retry_interval: 0.1,
        retry_interval_randomness: 0.5,
        retry_backoff_factor: 2,
        http_proxy: nil,
        log_regexp_timeout: nil
      )
    end

    it 'configures connection establishment separately from request duration' do
      client = described_class.new(provider, config)

      expect(client.connection.options.open_timeout).to eq(5)
      expect(client.connection.options.timeout).to eq(30)
    end

    it 'configures a streaming request with a maximum idle gap' do
      client = described_class.new(provider, config)
      request = client.connection.build_request(:post)
      request.options.on_data = proc {}

      client.send(:setup_stream_timeout, request)

      expect(request.options.timeout).to eq(config.request_timeout)
      expect(request.options.read_timeout).to eq(300)
      expect(request.options.context[:llm_stream_idle_callback]).to be_a(Proc)
    end

    it 'gives net-http streaming requests an open and per-read deadline' do
      client = described_class.new(provider, config)
      request = client.connection.build_request(:post)
      request.options.on_data = proc {}
      client.send(:setup_stream_timeout, request)
      env = Faraday::Env.from(
        method: :post,
        url: URI('http://127.0.0.1/stream'),
        request: request.options,
        request_headers: {},
        ssl: {}
      )

      http = Faraday::Adapter::NetHttp.new.send(:build_connection, env)

      expect(http.open_timeout).to eq(5)
      expect(http.read_timeout).to eq(300)
    end

    it 'aborts a constructed libcurl request after the maximum idle gap' do
      client = described_class.new(provider, config)
      request = client.connection.build_request(:post)
      request.options.on_data = proc {}
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(0, 0, 1, 301, 602)
      client.send(:setup_stream_timeout, request)

      env = Faraday::Env.from(
        method: :post,
        url: URI('http://127.0.0.1/stream'),
        request: request.options,
        request_headers: {},
        ssl: {}
      )
      adapter = Legion::Extensions::Llm::Connection::Typhoeus.new
      typhoeus_request = adapter.send(:typhoeus_request, env)
      callback = typhoeus_request.options[:xferinfofunction]

      expect(typhoeus_request.options[:noprogress]).to eq(0)
      expect(callback.call(nil, 0, 1, 0, 0)).to eq(0)
      expect(callback.call(nil, 0, 2, 0, 0)).to eq(0)
      expect(callback.call(nil, 0, 2, 0, 0)).to eq(1)
    end

    it 'keeps configured Faraday timeouts while removing only the native streaming total limit' do
      client = described_class.new(provider, config)
      request = client.connection.build_request(:post)
      request.options.on_data = proc {}
      client.send(:setup_stream_timeout, request)
      env = Faraday::Env.from(method: :post, url: URI('http://127.0.0.1/stream'),
                              request: request.options, request_headers: {}, ssl: {})
      adapter = Legion::Extensions::Llm::Connection::Typhoeus.new(nil, timeout: 1, timeout_ms: 1000)
      native = adapter.send(:request, env)
      expect(request.options.timeout).to eq(30)
      expect(request.options.read_timeout).to eq(300)
      expect(native.options).not_to have_key(:timeout)
      expect(native.options).not_to have_key(:timeout_ms)
      expect(native.options[:connecttimeout_ms]).to eq(5000)

      ordinary_request = client.connection.build_request(:get)
      ordinary_env = Faraday::Env.from(method: :get, url: URI('http://127.0.0.1/status'),
                                       request: ordinary_request.options, request_headers: {}, ssl: {})
      ordinary = adapter.send(:request, ordinary_env)
      expect(ordinary.options[:timeout_ms]).to eq(30_000)

      raw_stream = client.connection.build_request(:get)
      raw_stream.options.on_data = proc {}
      raw_env = Faraday::Env.from(method: :get, url: URI('http://127.0.0.1/raw-stream'),
                                  request: raw_stream.options, request_headers: {}, ssl: {})
      expect(adapter.send(:request, raw_env).options[:timeout_ms]).to eq(30_000)
    end

    it 'gives each retried native transfer a fresh idle window' do
      client = described_class.new(provider, config)
      request = client.connection.build_request(:post)
      request.options.on_data = proc {}
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(0, 0, 301, 302, 303)
      client.send(:setup_stream_timeout, request)
      env = Faraday::Env.from(method: :post, url: URI('http://127.0.0.1/stream'),
                              request: request.options, request_headers: {}, ssl: {})
      adapter = Legion::Extensions::Llm::Connection::Typhoeus.new
      first = adapter.send(:typhoeus_request, env)
      expect(first.options[:xferinfofunction].call(nil, 0, 0, 0, 0)).to eq(1)

      retried = adapter.send(:typhoeus_request, env)
      expect(retried.options[:xferinfofunction].call(nil, 0, 0, 0, 0)).to eq(0)
    end

    it 'keeps independent idle deadlines when requests inherit the same frozen context' do
      client = described_class.new(provider, config)
      shared_context = { trace_id: 'stream-trace' }.freeze
      client.connection.options.context = shared_context
      first = client.connection.build_request(:post)
      second = client.connection.build_request(:post)
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(0, 0, 299, 301)
      [first, second].each do |request|
        request.options.on_data = proc {}
        client.send(:setup_stream_timeout, request)
      end

      expect(first.options.context[:llm_stream_idle_callback].call(nil, 0, 1, 0, 0)).to eq(0)
      expect(second.options.context[:llm_stream_idle_callback].call(nil, 0, 0, 0, 0)).to eq(1)
      expect(shared_context).to eq(trace_id: 'stream-trace')
    end

    it 'retains the native retry method policy' do
      connection = described_class.new(provider, config).connection
      retry_handler = connection.builder.handlers.find { |handler| handler.klass == Faraday::Retry::Middleware }
      retry_options = retry_handler.instance_variable_get(:@args).first

      expect(retry_options[:methods]).to include(:get, :post)
    end
  end

  describe 'retry attempts through the middleware stack' do
    let(:config) do
      Legion::Extensions::Llm::Configuration.new.tap do |configuration|
        configuration.logger = Logger.new(File::NULL)
        configuration.max_retries = 2
        configuration.retry_interval = 0
        configuration.retry_interval_randomness = 0
      end
    end
    let(:client) do
      provider = Legion::Extensions::Llm::Provider.allocate
      allow(provider).to receive_messages(api_base: 'http://127.0.0.1', headers: {})
      described_class.new(provider, config).tap do |connection|
        connection.connection.builder.adapter(:test, stubs)
        connection.connection.proxy = nil
      end
    end
    let(:stubs) { Faraday::Adapter::Test::Stubs.new }
    let(:attempts) { [] }
    let(:payload) { { model: 'deadline-fixture', messages: [{ role: 'user', content: 'generate once' }] } }

    after { client.close }

    {
      timeout: Faraday::TimeoutError,
      429 => Legion::Extensions::Llm::RateLimitError,
      529 => Legion::Extensions::Llm::OverloadedError,
      500 => Legion::Extensions::Llm::ServerError,
      502 => Legion::Extensions::Llm::ServiceUnavailableError,
      503 => Legion::Extensions::Llm::ServiceUnavailableError,
      504 => Legion::Extensions::Llm::ServiceUnavailableError
    }.each do |failure, error_class|
      context "when a request encounters #{failure}" do
        before do
          %i[get post].each do |method|
            stubs.public_send(method, '/generation') do |env|
              attempts << { method: env.method, body: env.body }
              raise Faraday::TimeoutError, 'fixture timeout' if failure == :timeout

              [failure, { 'Content-Type' => 'application/json' }, '{"error":{"message":"fixture failure"}}']
            end
          end
        end

        it 'honors configured zero retries for a generation POST' do
          config.max_retries = 0
          expect { client.post('/generation', payload) }.to raise_error(error_class)

          expect(attempts).to eq([{ method: :post, body: Legion::JSON.dump(payload) }])
        end

        it 'keeps configured retries for an ordinary POST' do
          expect { client.post('/generation', payload) }.to raise_error(error_class)

          expect(attempts).to eq(Array.new(3) { { method: :post, body: Legion::JSON.dump(payload) } })
        end

        it 'retries an idempotent GET until its configured attempt bound' do
          expect { client.get('/generation') }.to raise_error(error_class)

          expect(attempts).to eq(Array.new(3) { { method: :get, body: nil } })
        end
      end
    end

    it 'returns a successful GET after a transient timeout' do
      stubs.get('/generation') do |env|
        attempts << env.method
        raise Faraday::TimeoutError, 'fixture timeout' if attempts.one?

        [200, { 'Content-Type' => 'application/json' }, '{"status":"ready"}']
      end

      expect(client.get('/generation').body).to eq('status' => 'ready')
      expect(attempts).to eq(%i[get get])
    end
  end
end
