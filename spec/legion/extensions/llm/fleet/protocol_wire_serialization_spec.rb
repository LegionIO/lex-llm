# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Fleet::Protocol do
  let(:format) do
    Legion::Extensions::Llm::Canonical::ResponseFormat.build(
      type: :json_schema,
      schema: { type: 'object', properties: { 'schema' => { type: 'string' } } },
      name: 'result', strict: false
    )
  end

  it 'projects typed controls before the invocation claim is computed' do
    wire = described_class.serialize_arguments(
      params: { messages: [], response_format: format },
      version: 4, operation: :chat
    )
    expect(wire[:response_format]).to eq(format.to_h.merge(type: 'json_schema'))
    expect(wire[:response_format]).not_to be(format)
    expect(wire[:response_format][:schema]['properties']).to have_key('schema')
    expect(wire[:required_features]).to eq([Legion::Extensions::Llm::ProviderContract::RESPONSE_FORMAT_FEATURE])

    expect do
      described_class.require_wire_arguments(params: { messages: [], response_format: format }, version: 4, operation: :chat)
    end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /unprojected executable value/)
    expect do
      described_class.require_wire_arguments(params: { messages: [], response_format: format.to_h }, version: 4, operation: :chat)
    end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /unprojected executable value Symbol/)
    expect do
      described_class.require_wire_arguments(params: wire, version: 4, operation: :chat)
    end.not_to raise_error
  end

  it 'rejects executable objects rather than stringifying them into a signed map' do
    expect do
      described_class.serialize_arguments(params: { messages: [Object.new] }, version: 4, operation: :chat)
    end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /unprojected executable value/)
  end

  it 'rejects duplicate control spellings and non-finite numbers' do
    expect do
      described_class.serialize_arguments(params: { response_format: {}, 'response_format' => {} }, version: 4, operation: :chat)
    end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /duplicate/)
    expect do
      described_class.serialize_arguments(params: { messages: [], temperature: Float::NAN }, version: 3, operation: :chat)
    end.to raise_error(Legion::Extensions::Llm::Fleet::ContractError, /finite/)
  end
end
