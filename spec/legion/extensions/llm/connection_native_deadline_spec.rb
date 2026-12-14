# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../support/stream_endpoint'

RSpec.describe Legion::Extensions::Llm::Connection do
  around do |example|
    saved = Legion::Settings.loader.settings[:extensions]
    Legion::Settings.loader.settings[:extensions] = { llm: Legion::Extensions::Llm.default_settings }
    example.run
  ensure
    if saved.nil?
      Legion::Settings.loader.settings.delete(:extensions)
    else
      Legion::Settings.loader.settings[:extensions] = saved
    end
  end

  {
    typhoeus: Faraday::ConnectionFailed,
    net_http: Faraday::TimeoutError
  }.each do |adapter, idle_error|
    context "with the #{adapter} adapter" do
      let(:config) do
        Legion::Extensions::Llm::Configuration.new.tap do |configuration|
          configuration.logger = Logger.new(File::NULL)
          configuration.request_timeout = 0.1
          configuration.open_timeout = 0.5
          configuration.stream_idle_timeout = 0.25
          configuration.max_retries = 0
        end
      end
      let(:connections) { [] }
      let(:endpoints) { [] }
      let(:build_connection) do
        lambda do |endpoint|
          provider = instance_double(Legion::Extensions::Llm::Provider,
                                     api_base: endpoint.url,
                                     headers: { 'Authorization' => 'Bearer stream-fixture' },
                                     parse_error: nil)
          client = described_class.new(provider, config)
          client.connection.builder.adapter(:net_http) if adapter == :net_http
          client.connection.proxy = nil
          connections << client
          client
        end
      end
      let(:build_endpoint) do
        lambda do |**options|
          endpoint = SpecSupport::StreamEndpoint.new(**options)
          endpoints << endpoint
          endpoint
        end
      end

      after do
        endpoints.each(&:close)
        connections.each(&:close)
      end

      it 'aborts an idle stream before allowing a new progressing stream' do
        payload = { model: 'deadline-fixture', prompt: 'stream once' }
        idle_endpoint = build_endpoint.call(chunks: %w[initial tail], stall: true, stall_timeout: 2)
        idle_connection = build_connection.call(idle_endpoint)
        idle_received = []

        expect do
          idle_connection.post('/stream', payload) do |request|
            request.options.on_data = proc { |chunk, *_| idle_received << chunk }
          end
        end.to raise_error(idle_error)

        idle_endpoint.wait_until_ready
        idle_endpoint.release
        idle_endpoint.finish
        expect(idle_received.join).to eq('initial')
        expect(idle_endpoint.requests.size).to eq(1)
        expect(idle_endpoint.requests.first[:body]).to eq(Legion::JSON.dump(payload))
        idle_connection.close

        progress_endpoint = build_endpoint.call(chunks: %w[alpha beta gamma delta], delay: 0.08)
        progress_connection = build_connection.call(progress_endpoint)
        progress_received = []
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        progress_connection.post('/stream', payload) do |request|
          request.options.on_data = proc { |chunk, *_| progress_received << chunk }
        end
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
        progress_endpoint.finish

        expect(elapsed).to be > config.request_timeout
        expect(progress_received.join).to eq('alphabetagammadelta')
        expect(progress_endpoint.requests.size).to eq(1)
        expect(progress_endpoint.requests.first[:body]).to eq(Legion::JSON.dump(payload))
      end
    end
  end
end
