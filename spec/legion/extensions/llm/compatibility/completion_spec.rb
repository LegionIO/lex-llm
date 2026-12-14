# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Compatibility::Completion do
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:request) { canonical::Request.build }
  let(:invalid) { Legion::Extensions::Llm::Errors::InvalidResponseFormat }

  it 'normalizes historical Params precedence before validating a losing schema' do
    params = canonical::Params.build(response_format: 'json_object', temperature: 0.2)
    result = described_class.normalize(request:, params:, schema: Object.new, legacy_policy: :params_first)
    expect(result.profile).to eq(:baseline)
    expect(result.request.response_format.type).to eq(:json_object)
    expect(result.request.params.response_format).to be_nil
    expect(result.request.params.temperature).to eq(0.2)
    expect(params.response_format).to eq('json_object')
  end

  it 'normalizes historical schema precedence before validating a losing Params mode' do
    params = canonical::Params.build(response_format: 'not-a-mode')
    result = described_class.normalize(request:, params:, schema: {}, legacy_policy: :schema_first)
    expect(result.request.response_format.type).to eq(:json_schema)
    expect(result.request.response_format.strict).to be_nil
    expect(result.request.response_format.schema).to eq({})
  end

  it 'preserves historical false schema absence' do
    result = described_class.normalize(request:, schema: false, legacy_policy: :schema_first)
    expect(result.request.response_format).to be_nil
  end

  it 'decodes supported nested OpenAI and core legacy envelopes equivalently' do
    format = canonical::ResponseFormat.build(type: :json_schema, schema: {}, name: 'result', strict: false)
    [{ type: :json_schema, schema: {}, name: 'result', strict: false },
     { type: 'json_schema', json_schema: { schema: {}, name: 'result', strict: false } }].each do |legacy|
      result = described_class.normalize(request:, params: canonical::Params.build(response_format: legacy),
                                         response_format: format, legacy_policy: :params_first)
      expect(result.request.response_format).to eq(format)
      expect(result.profile).to eq(:response_format)
    end
  end

  it 'strictly rejects conflicts with typed controls including historically losing controls' do
    format = canonical::ResponseFormat.build(type: :json_object)
    params = canonical::Params.build(response_format: 'json_object')
    expect do
      described_class.normalize(request:, params:, response_format: format, schema: {}, legacy_policy: :params_first)
    end.to raise_error(invalid)
    expect do
      described_class.normalize(request:, params:, schema: {}, legacy_policy: :reject_conflicts)
    end.to raise_error(invalid)
  end

  it 'never interprets a malformed legacy format as unconstrained text' do
    expect do
      described_class.normalize(request:, params: canonical::Params.build(response_format: 'unknown'), legacy_policy: :params_first)
    end.to raise_error(invalid)
  end

  it 'projects authoritative refusal to visible legacy text and error rather than filtering' do
    response = canonical::Response.build(text: 'declined', stop_reason: :refusal)
    baseline = described_class.project_response(response:, profile: :baseline)
    expect([baseline.text, baseline.refusal, baseline.stop_reason]).to eq(['declined', nil, :error])
    expect(baseline.metadata[:refusal][:text]).to eq('declined')
    expect(described_class.project_response(response:, profile: :response_format)).to equal(response)
    empty = described_class.project_response(response: canonical::Response.build(stop_reason: :refusal), profile: :baseline)
    expect([empty.text, empty.stop_reason]).to eq(['', :error])
  end

  it 'keeps incomplete outcomes and execution identity in legacy-readable metadata' do
    response = canonical::Response.build(refusal: 'declined', stop_reason: :max_tokens,
                                         tool_calls: [canonical::ToolCall.build(name: 'lookup', execution_id: 'exec-1')])
    baseline = described_class.project_response(response:, profile: :baseline)
    expect([baseline.text, baseline.stop_reason]).to eq(['declined', :max_tokens])
    expect(baseline.tool_calls.first.execution_id).to be_nil
    expect(baseline.tool_calls.first.metadata[:execution_id]).to eq('exec-1')
  end

  it 'does not invent tool calls in ordinary text and terminal wire chunks' do
    chunks = [
      canonical::Chunk.text_delta(delta: 'ordinary answer', request_id: 'request-1'),
      canonical::Chunk.done(request_id: 'request-1', stop_reason: :end_turn)
    ]
    wire = chunks.map do |chunk|
      projected = described_class.project_chunk(chunk: chunk, profile: :baseline)
      Legion::JSON.load(Legion::JSON.dump(projected.to_h))
    end

    expect(wire.first).to include(type: 'text_delta', delta: 'ordinary answer')
    expect(wire.last).to include(type: 'done', stop_reason: 'end_turn')
    wire.each { |chunk| expect(chunk).not_to have_key(:tool_call) }
  end

  %i[symbol string].each do |key_style|
    it "projects streamed execution identity into legacy metadata for #{key_style} keys" do
      metadata = { trace: 'preserved', execution_id: 'old-annotation' }
      fragment = { id: 'tool-1', name: 'lookup', arguments: '{"value":', execution_id: 'exec-1', metadata: metadata }
      if key_style == :string
        metadata = metadata.transform_keys(&:to_s)
        fragment = fragment.transform_keys(&:to_s).merge('metadata' => metadata)
      end
      metadata.freeze
      fragment.freeze
      chunk = canonical::Chunk.tool_call_delta(tool_call: fragment, request_id: 'request-1')

      projected = described_class.project_chunk(chunk: chunk, profile: :baseline)
      wire = Legion::JSON.load(Legion::JSON.dump(projected.to_h))

      expect(wire[:tool_call]).to include(
        id: 'tool-1', name: 'lookup', arguments: '{"value":',
        metadata: { trace: 'preserved', execution_id: 'exec-1' }
      )
      expect(wire[:tool_call]).not_to have_key(:execution_id)
      identity_key = key_style == :string ? 'execution_id' : :execution_id
      expect(fragment[identity_key]).to eq('exec-1')
      expect(metadata[identity_key]).to eq('old-annotation')
    end
  end
end
