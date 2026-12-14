# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Canonical do
  let(:canonical) { described_class }

  it 'preserves old positional indices and arities while appending nil fields' do
    request = canonical::Request.new('id', [], nil, {}, nil, nil, nil, false, nil, nil, {}, {})
    response = canonical::Response.new('ok', nil, [], nil, :end_turn, 'model', {}, {})
    call = canonical::ToolCall.new('call', nil, 'lookup', {}, :client, nil, nil, nil, nil, nil, nil, nil, nil, nil, {})
    expect(request.id).to eq('id')
    expect(request.response_format).to be_nil
    expect(response.text).to eq('ok')
    expect(response.refusal).to be_nil
    expect(call.name).to eq('lookup')
    expect(call.execution_id).to be_nil
    expect(request.to_h).not_to have_key(:response_format)
    expect(response.to_h).not_to have_key(:refusal)
    expect(call.to_h).not_to have_key(:execution_id)
    expect(canonical::Response.new(*response.deconstruct)).to eq(response)
  end

  it 'keeps public Params carriers available to unchanged old Request readers' do
    ['json_object', { type: 'json_object' }].each do |value|
      params = canonical::Params.build(response_format: value)
      request = canonical::Request.build(params:)
      expect(request.params.response_format).to eq(value)
      expect(request.params.to_h[:response_format]).to eq(value)
      expect(request.response_format).to be_nil
    end
  end

  it 'round trips named formats and execution identity without metadata relocation' do
    request = canonical::Request.build(response_format: canonical::ResponseFormat.build(type: :json_object))
    restored = canonical::Request.from_hash(Legion::JSON.load(Legion::JSON.dump(request)))
    expect(restored.response_format).to eq(request.response_format)
    call = canonical::ToolCall.build(name: 'lookup', execution_id: 'execution-1')
    expect(call.with_result(result: { ok: true }, status: :success).execution_id).to eq('execution-1')
    chunk = canonical::Chunk.tool_call_delta(tool_call: call, request_id: 'req')
    rebuilt = canonical::Chunk.from_hash(Legion::JSON.load(Legion::JSON.dump(chunk)))
    expect(rebuilt.tool_call).to be_a(canonical::ToolCall)
    expect(rebuilt.tool_call.execution_id).to eq('execution-1')
  end

  it 'normalizes explicit and terminal-only refusal in actual constructors' do
    [canonical::Response.method(:new), canonical::Response.method(:build), canonical::Response.method(:from_hash)].each do |factory|
      response = factory.call(text: 'declined', stop_reason: :refusal)
      expect([response.text, response.refusal, response.stop_reason]).to eq(['', 'declined', :refusal])
      empty = factory.call(text: '', stop_reason: :refusal)
      expect(empty.refusal).to eq('')
      explicit = factory.call(text: '', refusal: '', stop_reason: :end_turn)
      expect(explicit.stop_reason).to eq(:refusal)
    end
    ordinary = canonical::Response.build(text: 'I cannot help', stop_reason: :end_turn)
    expect(ordinary.refusal).to be_nil
    expect(ordinary.with(refusal: 'no').stop_reason).to eq(:refusal)
  end

  it 'retains stronger incomplete terminals and rejects invalid refusal data' do
    %i[max_tokens content_filter error].each do |reason|
      response = canonical::Response.build(refusal: 'declined', stop_reason: reason)
      expect(response.stop_reason).to eq(reason)
      expect(response.refusal).to eq('declined')
    end
    expect { canonical::Response.new(refusal: false) }.to raise_error(ArgumentError)
    expect { canonical::Chunk.refusal_delta(delta: nil, request_id: 'req') }.to raise_error(ArgumentError)
    expect(canonical::Chunk.refusal_delta(delta: '', request_id: 'req').delta).to eq('')
  end
end
