# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Provider do
  let(:llm) { Legion::Extensions::Llm }
  let(:canonical) { llm::Canonical }
  let(:messages) { [canonical::Message.build(role: :user, content: 'hello')] }
  let(:provider_class) do
    Class.new(Legion::Extensions::Llm::Provider) do
      include Legion::Extensions::Llm::Provider::OpenAICompatible

      def api_base = 'https://format.invalid'
      def response_format_capabilities(model:, **) = model == 'native' ? %i[json_mode structured_output] : []
    end
  end
  let(:provider) do
    provider_class.const_set(:EXECUTION_FEATURES, [llm::ProviderContract::RESPONSE_FORMAT_FEATURE].freeze)
    provider_class.new(llm.config)
  end

  def transport_for(provider, content: 'answer', refusal: nil, finish: 'stop', stream_events: nil)
    payloads = []
    connection = Object.new
    connection.define_singleton_method(:post) do |_url, payload, &block|
      payloads << payload
      request = Struct.new(:headers, :options).new({}, Struct.new(:on_data).new)
      block&.call(request)
      if payload[:stream]
        env = Struct.new(:status).new(200)
        events = stream_events || [
          { choices: [{ delta: { content:, refusal: }.compact }] },
          { choices: [{ delta: {}, finish_reason: finish }] }
        ]
        events.each { |event| request.options.on_data.call("data: #{Legion::JSON.dump(event)}\n\n", 0, env) }
      end
      Struct.new(:body, keyword_init: true).new(
        body: { 'choices' => [{ 'message' => { 'content' => content, 'refusal' => refusal }, 'finish_reason' => finish }] }
      )
    end
    provider.instance_variable_set(:@connection, connection)
    payloads
  end

  it 'keeps the exact old renderer keyword set including schema and no new nil control' do
    baseline = provider_class.new(llm.config)
    baseline.define_singleton_method(:render_payload) do |_messages, tools:, model:, stream:, schema:, thinking:, params:, tool_prefs:| # rubocop:disable Metrics/ParameterLists
      { tools:, model:, stream:, schema:, thinking:, params:, tool_prefs: }
    end
    payloads = transport_for(baseline)
    expect(baseline.chat(messages, model: 'old').text).to eq('answer')
    expect(payloads.first.keys).to eq(%i[tools model stream schema thinking params tool_prefs])
    expect do
      baseline.chat(messages, model: 'old', response_format: canonical::ResponseFormat.build(type: :text))
    end.to raise_error(llm::Errors::UnsupportedExecutionFeature)
    expect(payloads.size).to eq(1)
  end

  it 'does not inherit a blanket declaration from an opted-in superclass' do
    parent = provider.class
    child = Class.new(parent).new(llm.config)
    expect(llm::ProviderContract.execution_features(callable: child)).to eq([])
  end

  it 'renders one typed schema without dropping keywords or changing strict false' do
    payloads = transport_for(provider)
    format = canonical::ResponseFormat.build(type: :json_schema, schema: { properties: { password: {}, token: {} } }, strict: false)
    provider.chat(messages, model: 'native', response_format: format)
    wire = payloads.first.fetch(:response_format)
    expect(wire).to eq(type: 'json_schema', json_schema: { name: 'response', strict: false, schema: format.schema })
    expect(payloads.first).not_to have_key(:schema)
  end

  %i[chat stream_chat].each do |operation|
    %i[text json_object json_schema].each do |type|
      it "treats schema false like nil with typed #{type} in public #{operation}" do
        payloads = transport_for(provider)
        format = canonical::ResponseFormat.build(type:, **(type == :json_schema ? { schema: {} } : {}))
        responses = [nil, false].map do |schema|
          if operation == :stream_chat
            chunks = []
            result = provider.stream_chat(messages, model: 'native', schema:, response_format: format) { |chunk| chunks << chunk }
            expect(chunks.select(&:text_delta?).map(&:delta).join).to eq('answer')
            expect(chunks.select(&:done?).map(&:stop_reason)).to eq([:end_turn])
            result
          else
            provider.chat(messages, model: 'native', schema:, response_format: format)
          end
        end
        expect(responses.map(&:text)).to eq(%w[answer answer])
        expect(payloads.size).to eq(2)
        expect(payloads.last).to eq(payloads.first)
        expect(payloads.first.fetch(:response_format).fetch(:type)).to eq(type.to_s)
      end
    end

    it "rejects a malformed winning legacy control before #{operation} transport" do
      payloads = transport_for(provider)
      params = canonical::Params.build(response_format: 'unknown')
      expect do
        provider.public_send(operation, messages, model: 'native', params:, schema: {}) { |_chunk| nil }
      end.to raise_error(llm::Errors::InvalidResponseFormat)
      expect(payloads).to be_empty
    end

    it "preserves params-first precedence over an ignored malformed schema in #{operation}" do
      payloads = transport_for(provider)
      params = canonical::Params.build(response_format: 'json_object')
      response = provider.public_send(operation, messages, model: 'native', params:, schema: Object.new) { |_chunk| nil }
      expect(response.text).to eq('answer')
      expect(payloads.first.fetch(:response_format)).to eq(type: 'json_object')
    end
  end

  it 'validates exact native mode and whole-string names before any transport call' do
    payloads = transport_for(provider)
    invalid_name = canonical::ResponseFormat.build(type: :json_schema, schema: {}, name: "valid\ninvalid")
    expect { provider.chat(messages, model: 'native', response_format: invalid_name) }
      .to raise_error(llm::Errors::InvalidResponseFormat) { |error| expect(error.outcome.kind).to eq(:invalid_request) }
    expect { provider.chat(messages, model: 'old', response_format: canonical::ResponseFormat.build(type: :json_object)) }
      .to raise_error(llm::Errors::UnsupportedExecutionFeature)
    expect(payloads).to be_empty
  end

  it 'projects legacy sync refusals and retains first-class modern refusals per call' do
    transport_for(provider, content: '', refusal: 'declined')
    legacy = provider.chat(messages, model: 'native', schema: {})
    modern = provider.chat(messages, model: 'native', response_format: canonical::ResponseFormat.build(type: :text))
    expect([legacy.text, legacy.refusal, legacy.stop_reason]).to eq(['declined', nil, :error])
    expect([modern.text, modern.refusal, modern.stop_reason]).to eq(['', 'declined', :refusal])
  end

  it 'keeps constrained think-tag literals intact in actual sync and stream paths' do
    text = '{"value":"<think>literal</think>"}'
    transport_for(provider, content: text)
    format = canonical::ResponseFormat.build(type: :json_object)
    expect(provider.chat(messages, model: 'native', response_format: format).text).to eq(text)
    chunks = []
    response = provider.stream_chat(messages, model: 'native', response_format: format) { |chunk| chunks << chunk }
    expect(response.text).to eq(text)
    expect(chunks.select(&:text_delta?).map(&:delta).join).to eq(text)
    expect(chunks.count(&:done?)).to eq(1)
  end

  it 'emits one legacy non-success terminal without replaying terminal-only refusal text' do
    transport_for(provider, content: 'declined', finish: 'refusal')
    chunks = []
    response = provider.stream_chat(messages, model: 'native') { |chunk| chunks << chunk }
    expect(chunks.select(&:text_delta?).map(&:delta).join).to eq('declined')
    expect(chunks.count(&:done?)).to eq(1)
    expect(chunks.last.stop_reason).to eq(:error)
    expect(chunks.none?(&:refusal_delta?)).to be(true)
    expect([response.text, response.stop_reason]).to eq(['declined', :error])
  end

  it 'deduplicates simultaneous and split mirrored refusal deltas in baseline streams' do
    mirrored = [
      { choices: [{ delta: { content: 'declined', refusal: 'declined' } }] },
      { choices: [{ delta: {}, finish_reason: 'stop' }] }
    ]
    transport_for(provider, stream_events: mirrored)
    chunks = []
    response = provider.stream_chat(messages, model: 'native') { |chunk| chunks << chunk }
    expect(chunks.select(&:text_delta?).map(&:delta).join).to eq('declined')
    expect(chunks.none?(&:refusal_delta?)).to be(true)
    expect(chunks.count(&:done?)).to eq(1)
    expect(response.text).to eq('declined')

    split = [
      { choices: [{ delta: { content: 'de', refusal: 'de' } }] },
      { choices: [{ delta: { content: 'clined', refusal: 'clined' } }] },
      { choices: [{ delta: {}, finish_reason: 'stop' }] }
    ]
    transport_for(provider, stream_events: split)
    chunks = []
    response = provider.stream_chat(messages, model: 'native') { |chunk| chunks << chunk }
    expect(chunks.select(&:text_delta?).map(&:delta).join).to eq('declined')
    expect(chunks.count(&:done?)).to eq(1)
    expect(response.text).to eq('declined')
  end

  it 'deduplicates mirrored refusal text when content waits in the preamble buffer' do
    events = [
      { choices: [{ delta: { content: 'I need', refusal: 'I need' } }] },
      { choices: [{ delta: {}, finish_reason: 'stop' }] }
    ]
    transport_for(provider, stream_events: events)
    chunks = []
    response = provider.stream_chat(messages, model: 'native') { |chunk| chunks << chunk }
    expect(chunks.select(&:text_delta?).map(&:delta).join).to eq('I need')
    expect(chunks.count(&:done?)).to eq(1)
    expect(response.text).to eq('I need')
  end

  it 'retains modern refusal channels even when refusal text equals content' do
    format = canonical::ResponseFormat.build(type: :text)
    [
      { content: 'declined', refusal: 'declined' },
      {
        stream_events: [
          { choices: [{ delta: { content: 'declined' } }] },
          { choices: [{ delta: {}, message: { refusal: 'declined' }, finish_reason: 'refusal' }] }
        ]
      }
    ].each do |wire|
      transport_for(provider, **wire)
      chunks = []
      response = provider.stream_chat(messages, model: 'native', response_format: format) { |chunk| chunks << chunk }
      expect(chunks.select(&:text_delta?).map(&:delta).join).to eq('declined')
      expect(chunks.select(&:refusal_delta?).map(&:delta).join).to eq('declined')
      expect(chunks.count(&:done?)).to eq(1)
      expect(chunks.last.stop_reason).to eq(:refusal)
      expect([response.text, response.refusal, response.stop_reason]).to eq(['', 'declined', :refusal])
    end
  end

  it 'emits a distinct authoritative terminal refusal after ordinary stream text' do
    events = [
      { choices: [{ delta: { content: 'Checking request.' } }] },
      { choices: [{ delta: {}, message: { refusal: 'Request denied.' }, finish_reason: 'refusal' }] }
    ]
    transport_for(provider, stream_events: events, content: 'Checking request.', refusal: 'Request denied.', finish: 'refusal')
    chunks = []
    response = provider.stream_chat(messages, model: 'native') { |chunk| chunks << chunk }
    expect(chunks.select(&:text_delta?).map(&:delta)).to eq(['Checking request.', 'Request denied.'])
    expect(chunks.none?(&:refusal_delta?)).to be(true)
    expect(chunks.count(&:done?)).to eq(1)
    expect(chunks.last.stop_reason).to eq(:error)
    expect([response.text, response.stop_reason]).to eq(["Checking request.\nRequest denied.", :error])
  end

  it 'does not share profiles between concurrent legacy and typed invocations' do
    target = provider
    transport_for(target, content: '', refusal: 'declined')
    ready = Queue.new
    start = Queue.new
    threads = [nil, canonical::ResponseFormat.build(type: :text)].map do |format|
      Thread.new do
        ready << true
        start.pop
        target.chat(messages, model: 'native', response_format: format)
      end
    end
    2.times { ready.pop }
    2.times { start << true }
    legacy, modern = threads.map(&:value)
    expect([legacy.text, legacy.stop_reason]).to eq(['declined', :error])
    expect([modern.refusal, modern.stop_reason]).to eq(['declined', :refusal])
  end
end
