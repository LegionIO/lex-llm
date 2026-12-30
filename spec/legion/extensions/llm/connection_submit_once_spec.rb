# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Connection do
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
      request_timeout: 300,
      open_timeout: 5,
      stream_idle_timeout: 300,
      max_retries: 3,
      retry_interval: 0,
      retry_interval_randomness: 0,
      retry_backoff_factor: 0,
      http_proxy: nil,
      log_regexp_timeout: nil
    )
  end

  let(:submission_count) { [] }
  let(:stubs) do
    Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post('/v1/chat/completions') do |_env|
        submission_count << 1
        raise Faraday::TimeoutError, 'simulated timeout'
      end
    end
  end
  let(:connection) { described_class.new(provider, config) }

  before do
    connection.connection.builder.adapter :test, stubs
  end

  describe 'submit_once: true suppresses adapter retries' do
    it 'submits exactly once when submit_once is true, despite retriable failure' do
      expect { connection.post('/v1/chat/completions', {}, submit_once: true) }
        .to raise_error(Faraday::TimeoutError)

      expect(submission_count.size).to eq(1)
    end

    it 'retries normally when submit_once is absent (default false)' do
      expect { connection.post('/v1/chat/completions', {}) }
        .to raise_error(Faraday::TimeoutError)

      # max_retries=3 means 1 initial + 3 retries = 4 total submissions
      expect(submission_count.size).to eq(4)
    end

    it 'retries normally when submit_once is explicitly false' do
      expect { connection.post('/v1/chat/completions', {}, submit_once: false) }
        .to raise_error(Faraday::TimeoutError)

      expect(submission_count.size).to eq(4)
    end
  end

  describe 'shared connection isolation' do
    it 'does not leak submit_once between sequential requests on the same connection' do
      # First: submit_once request
      expect { connection.post('/v1/chat/completions', {}, submit_once: true) }
        .to raise_error(Faraday::TimeoutError)
      expect(submission_count.size).to eq(1)

      submission_count.clear
      # Second: ordinary request on the SAME connection retries normally
      expect { connection.post('/v1/chat/completions', {}) }
        .to raise_error(Faraday::TimeoutError)
      expect(submission_count.size).to eq(4)
    end
  end

  describe 'retry middleware configuration' do
    it 'retries POST requests for transient failures via retry_if gate' do
      retry_handler = connection.connection.builder.handlers.find { |handler| handler.klass == Faraday::Retry::Middleware }
      retry_options = retry_handler.instance_variable_get(:@args).first

      # methods is empty — retry_if handles method allowlist
      expect(retry_options[:methods]).to eq([])
      expect(retry_options[:retry_if]).to be_a(Proc)
    end
  end
end
