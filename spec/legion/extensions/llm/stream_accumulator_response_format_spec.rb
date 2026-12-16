# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::StreamAccumulator do
  let(:llm) { Legion::Extensions::Llm }
  let(:canonical) { llm::Canonical }

  it 'implements all literal refusal fixtures through accumulation and JSON reconstruction' do
    fixtures = [
      [:text_delta, 'declined', :refusal, '', 'declined', :refusal],
      [nil, nil, :refusal, '', '', :refusal],
      [:refusal_delta, 'declined', :end_turn, '', 'declined', :refusal],
      [:text_delta, 'I cannot help', :end_turn, 'I cannot help', nil, :end_turn],
      [:refusal_delta, 'declined', :max_tokens, '', 'declined', :max_tokens]
    ]
    fixtures.each do |fixture|
      type, delta, terminal, text, refusal, reason = fixture
      accumulator = llm::StreamAccumulator.new
      accumulator.add(canonical::Chunk.build(type:, delta:)) if type
      accumulator.add(canonical::Chunk.done(request_id: 'req', stop_reason: terminal))
      accumulator.flush_pending_chunk
      response = accumulator.to_response
      restored = canonical::Response.from_hash(Legion::JSON.load(Legion::JSON.dump(response)))
      expect([restored.text, restored.refusal, restored.stop_reason]).to eq([text, refusal, reason])
      projected = llm::Compatibility::Completion.project_response(response: restored, profile: :baseline)
      expect(projected.stop_reason).to eq(reason == :refusal ? :error : reason)
      expect(projected.text).to eq(refusal || text)
    end
  end

  it 'reconciles matching final refusal snapshots instead of appending them' do
    accumulator = llm::StreamAccumulator.new
    first = canonical::Chunk.refusal_delta(delta: 'declined', request_id: 'req')
    accumulator.add(first)
    repeated = canonical::Chunk.refusal_delta(delta: 'declined', request_id: 'req', metadata: { snapshot: true })
    expect(accumulator.add(repeated)).to eq([])
    expect(accumulator.to_response.refusal).to eq('declined')
  end

  it 'emits only the unseen suffix of an extended refusal snapshot' do
    accumulator = llm::StreamAccumulator.new
    accumulator.add(canonical::Chunk.refusal_delta(delta: 'decl', request_id: 'req'))
    emitted = accumulator.add(
      canonical::Chunk.refusal_delta(delta: 'declined', request_id: 'req', metadata: { snapshot: true })
    )
    expect(emitted.map(&:delta)).to eq(['ined'])
    expect(accumulator.to_response.refusal).to eq('declined')
  end

  it 'emits a distinct authoritative refusal snapshot after ordinary answer content' do
    accumulator = llm::StreamAccumulator.new
    accumulator.add(canonical::Chunk.text_delta(delta: 'Checking request.', request_id: 'req'))
    emitted = accumulator.add(
      canonical::Chunk.refusal_delta(delta: 'Request denied.', request_id: 'req', metadata: { snapshot: true })
    )
    expect(emitted.map(&:delta)).to eq(['Request denied.'])
    expect(accumulator.to_response.text).to eq('')
    expect(accumulator.to_response.refusal).to eq('Request denied.')
  end

  it 'preserves full and fragmented execution identities through accumulation' do
    accumulator = llm::StreamAccumulator.new
    call = canonical::ToolCall.build(name: 'lookup', id: 'call-1', execution_id: 'exec-1', arguments: { value: 1 })
    accumulator.add(canonical::Chunk.tool_call_delta(tool_call: call, request_id: 'req'))
    accumulator.add(canonical::Chunk.tool_call_delta(tool_call: { id: 'call-2', name: 'lookup', arguments: '{}', execution_id: 'exec-2' }, request_id: 'req'))
    expect(accumulator.to_response.tool_calls.map(&:execution_id)).to eq(%w[exec-1 exec-2])
    expect(accumulator.to_response.tool_calls.first.arguments).to eq(value: 1)
  end

  it 'keeps explicit reasoning separate from constrained literal answer text' do
    accumulator = llm::StreamAccumulator.new(response_format: canonical::ResponseFormat.build(type: :json_object))
    accumulator.add(canonical::Chunk.text_delta(delta: '{"x":"<think>literal</think>"}', request_id: 'req'))
    accumulator.add(canonical::Chunk.thinking_delta(delta: 'reasoning', request_id: 'req'))
    response = accumulator.to_response
    expect(response.text).to eq('{"x":"<think>literal</think>"}')
    expect(response.thinking.content).to eq('reasoning')
  end
end
