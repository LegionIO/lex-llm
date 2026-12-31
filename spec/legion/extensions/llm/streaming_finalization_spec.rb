# frozen_string_literal: true

require 'spec_helper'

module SpecSupport
  # A request-owned newline framing callback. It emits parsed wire frames, while
  # the real shared handle_stream, chunk parser and accumulator own Canonical.
  class FramedCallback
    def initialize(on_frame:, **)
      @on_frame = on_frame
      @buffer = +''
    end

    def call(bytes, *_delivery)
      @buffer << bytes
      while (line_end = @buffer.index("\n"))
        frame = @buffer.slice!(0..line_end)
        @on_frame.call(Legion::JSON.parse(frame, symbolize_names: false)) unless frame.strip.empty?
      end
    end

    def finish(**)
      @on_frame.call(Legion::JSON.parse(@buffer, symbolize_names: false)) unless @buffer.strip.empty?
      @buffer.clear
    end
  end

  class FramedProvider < Legion::Extensions::Llm::Provider
    include Legion::Extensions::Llm::Provider::OpenAICompatible

    def api_base = 'https://framing.example'

    def build_on_data_handler(&on_frame)
      SpecSupport::FramedCallback.new(on_frame: on_frame)
    end

    def finish_stream(callback:, **)
      callback.finish
    end
  end
end

RSpec.describe Legion::Extensions::Llm::Streaming do
  let(:provider) { SpecSupport::FramedProvider.new(Legion::Extensions::Llm.config) }
  let(:chunks) { [] }
  let(:messages) { [Legion::Extensions::Llm::Canonical::Message.build(content: 'Continue')] }

  def run_framed_request(parts:, requests: 1, status: 200, body: '', **, &consumer)
    callbacks = []
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post('/v1/chat/completions') do |env|
        callback = env.request.on_data
        callbacks << callback
        parts.each { |bytes| callback.call(bytes, bytes.bytesize, env) }
        [status, { 'content-type' => 'application/x-ndjson' }, body]
      end
    end
    provider.connection.connection.builder.adapter :test, stubs
    results = Array.new(requests) do
      provider.stream_chat(messages, model: 'selected') do |chunk|
        chunks << chunk
        consumer&.call(chunk)
      end
    end
    stubs.verify_stubbed_calls
    requests == 1 ? [results.first, callbacks.first] : [results, callbacks]
  end

  def terminal_frame(**)
    Legion::JSON.dump({ choices: [{ delta: { content: 'tail text' }, finish_reason: 'stop' }],
                        usage: { prompt_tokens: 2, completion_tokens: 3 } })
  end

  it 'publishes the public framing finish hook without changing the SSE default' do
    ordinary = Class.new(Legion::Extensions::Llm::Provider) do
      def api_base = 'https://sse.example'
    end.new(Legion::Extensions::Llm.config)
    callback = proc { raise 'the SSE callback must not be replayed at EOF' }
    expect(ordinary.public_methods).to include(:finish_stream)
    expect(ordinary.finish_stream(callback: callback)).to equal(callback)
  end

  it 'finishes the exact request callback before canonical text, usage and one done finalize' do
    tail = terminal_frame
    allow(provider).to receive(:finish_stream).and_call_original
    response, callback = run_framed_request(parts: [tail[0, 13], tail[13..]])
    expect(callback).to be_a(SpecSupport::FramedCallback)
    expect(provider).to have_received(:finish_stream).with(callback: callback)
    expect(response.text).to eq('tail text')
    expect(response.usage).to have_attributes(input_tokens: 2, output_tokens: 3)
    expect(response.stop_reason).to eq(:end_turn)
    expect(chunks.count(&:done?)).to eq(1)
    expect(chunks.last.usage).to eq(response.usage)
  end

  it 'does not share partial framing state between calls on the same provider' do
    responses, callbacks = run_framed_request(parts: [terminal_frame], requests: 2)
    expect(responses.first.text).to eq(responses.last.text)
    expect(callbacks.first).not_to equal(callbacks.last)
    expect(chunks.count(&:done?)).to eq(2)
  end

  it 'raises on a truncated final frame with one error chunk and no success done' do
    expect { run_framed_request(parts: ['{"choices":']) }.to raise_error(Legion::JSON::ParseError)
    expect(chunks.map(&:type)).to eq([:error])
  end

  it 'does not finalize framing after an HTTP failure' do
    allow(provider).to receive(:finish_stream).and_call_original
    expect do
      run_framed_request(parts: [], status: 503, body: Legion::JSON.dump({ error: { message: 'temporarily unavailable' } }))
    end.to raise_error(Legion::Extensions::Llm::ServiceUnavailableError)
    expect(provider).not_to have_received(:finish_stream)
    expect(chunks.map(&:type)).to eq([:error])
  end

  it 'preserves programming errors raised while finishing framing' do
    error = TypeError.new('framing defect')
    allow(provider).to receive(:finish_stream).and_raise(error)
    expect { run_framed_request(parts: []) }.to(raise_error { |raised| expect(raised).to equal(error) })
    expect(chunks.map(&:type)).to eq([:error])
  end

  it 'propagates a final done callback failure without sending an error afterward' do
    expect do
      run_framed_request(parts: [terminal_frame]) { |chunk| raise 'client done failure' if chunk.done? }
    end.to raise_error(RuntimeError, 'client done failure')
    expect(chunks.count(&:done?)).to eq(1)
    expect(chunks.none?(&:error?)).to be(true)
  end
end
