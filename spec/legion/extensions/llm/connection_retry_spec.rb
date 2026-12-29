# frozen_string_literal: true

require 'spec_helper'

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
        request_timeout: 300,
        max_retries: 2,
        retry_interval: 0,
        retry_interval_randomness: 0,
        retry_backoff_factor: 0,
        http_proxy: nil,
        log_regexp_timeout: nil
      )
    end

    let(:submissions) { [] }
    let(:stubs) do
      Faraday::Adapter::Test::Stubs.new do |stub|
        stub.post('/endpoint') do |_env|
          submissions << 1
          raise Faraday::TimeoutError, 'timeout'
        end
      end
    end
    let(:connection) { described_class.new(provider, config) }

    before { connection.connection.builder.adapter :test, stubs }

    it 'retries POST requests for transient failures' do
      expect { connection.post('/endpoint', {}) }.to raise_error(Faraday::TimeoutError)
      expect(submissions.size).to eq(3) # 1 initial + 2 retries
    end

    it 'does not retry PATCH requests' do
      patch_submissions = []
      patch_stubs = Faraday::Adapter::Test::Stubs.new do |stub|
        stub.patch('/endpoint') do |_env|
          patch_submissions << 1
          raise Faraday::TimeoutError, 'timeout'
        end
      end
      conn = described_class.new(provider, config)
      conn.connection.builder.adapter :test, patch_stubs

      expect { conn.connection.patch('/endpoint', {}) }.to raise_error(Faraday::TimeoutError)
      expect(patch_submissions.size).to eq(1)
    end
  end
end
