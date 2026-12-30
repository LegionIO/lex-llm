# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Provider submit_once transport control' do # rubocop:disable RSpec/DescribeClass
  let(:provider) do
    Class.new(Legion::Extensions::Llm::Provider) do
      include Legion::Extensions::Llm::Provider::OpenAICompatible

      def self.slug = 'submit_once_probe'
      def api_base = 'https://provider.example'
    end.new(config_for(max_retries: 2))
  end

  let(:submission_count) { [] }
  let(:messages) { [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'Test.')] }

  def config_for(max_retries:)
    cfg = Legion::Extensions::Llm.config.dup
    cfg.max_retries = max_retries
    cfg.retry_interval = 0
    cfg.retry_interval_randomness = 0
    cfg.retry_backoff_factor = 0
    cfg
  end

  def install_failing_stubs(provider_instance)
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post('/v1/chat/completions') do |_env|
        submission_count << 1
        raise Faraday::TimeoutError, 'simulated timeout'
      end
    end
    provider_instance.connection.connection.builder.adapter :test, stubs
    stubs
  end

  def install_success_stubs(provider_instance)
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post('/v1/chat/completions') do |env|
        submission_count << 1
        body = { model: 'selected', choices: [{ message: { role: 'assistant', content: 'OK' }, finish_reason: 'stop' }] }
        env.status = 200
        env.response_headers = { 'content-type' => 'application/json' }
        if env.request.on_data.is_a?(Proc)
          wire = "data: #{Legion::JSON.dump(body)}\n\ndata: [DONE]\n\n"
          env.request.on_data.call(wire, wire.bytesize, env)
          [200, env.response_headers, '']
        else
          [200, { 'content-type' => 'application/json' }, Legion::JSON.dump(body)]
        end
      end
    end
    provider_instance.connection.connection.builder.adapter :test, stubs
    stubs
  end

  describe 'chat with submit_once: true' do
    it 'submits exactly once on retriable failure' do
      install_failing_stubs(provider)

      expect { provider.chat(messages, model: 'selected', submit_once: true) }
        .to raise_error(Faraday::TimeoutError)

      expect(submission_count.size).to eq(1)
    end

    it 'retries normally without submit_once' do
      install_failing_stubs(provider)

      expect { provider.chat(messages, model: 'selected') }
        .to raise_error(Faraday::TimeoutError)

      # 1 initial + 2 retries = 3
      expect(submission_count.size).to eq(3)
    end

    it 'submits exactly once on success (control — submit_once does not interfere)' do
      install_success_stubs(provider)

      response = provider.chat(messages, model: 'selected', submit_once: true)
      expect(response).to be_a(Legion::Extensions::Llm::Canonical::Response)
      expect(response.text).to eq('OK')
      expect(submission_count.size).to eq(1)
    end
  end

  describe 'stream_chat with submit_once: true' do
    it 'submits exactly once on retriable failure' do
      install_failing_stubs(provider)

      chunks = []
      expect { provider.stream_chat(messages, model: 'selected', submit_once: true) { |c| chunks << c } }
        .to raise_error(Faraday::TimeoutError)

      expect(submission_count.size).to eq(1)
    end

    it 'retries normally without submit_once' do
      install_failing_stubs(provider)

      chunks = []
      expect { provider.stream_chat(messages, model: 'selected') { |c| chunks << c } }
        .to raise_error(Faraday::TimeoutError)

      expect(submission_count.size).to eq(3)
    end

    it 'submits exactly once on success (control — submit_once does not interfere)' do
      install_success_stubs(provider)

      chunks = []
      provider.stream_chat(messages, model: 'selected', submit_once: true) { |c| chunks << c }
      expect(chunks).to all(be_a(Legion::Extensions::Llm::Canonical::Chunk))
      expect(chunks.count(&:done?)).to eq(1)
      expect(submission_count.size).to eq(1)
    end
  end

  describe 'submit_once never reaches the provider payload' do
    it 'does not include submit_once in the serialized POST body' do
      payloads = []
      stubs = Faraday::Adapter::Test::Stubs.new do |stub|
        stub.post('/v1/chat/completions') do |env|
          payloads << Legion::JSON.load(env.body)
          body = { model: 'selected', choices: [{ message: { role: 'assistant', content: 'OK' }, finish_reason: 'stop' }] }
          [200, { 'content-type' => 'application/json' }, Legion::JSON.dump(body)]
        end
      end
      provider.connection.connection.builder.adapter :test, stubs

      provider.chat(messages, model: 'selected', submit_once: true)

      expect(payloads.size).to eq(1)
      expect(payloads.first).not_to have_key(:submit_once)
      expect(payloads.first).not_to have_key('submit_once')
    end
  end
end
