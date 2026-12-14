# frozen_string_literal: true

# Shared examples for adapters that explicitly declare canonical response-format support.
# Adapters opt in by passing the concrete provider class/instance and retain ownership
# of backend model capability evidence and transport setup.
RSpec.shared_examples 'a canonical response-format implementation' do |provider, model: 'conformance-model'|
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:feature) { Legion::Extensions::Llm::ProviderContract::RESPONSE_FORMAT_FEATURE }

  it 'declares the feature on the concrete callable only' do
    expect(Legion::Extensions::Llm::ProviderContract.execution_features(callable: provider)).to include(feature)
    inherited = Class.new(provider.class).new(provider.config)
    expect(Legion::Extensions::Llm::ProviderContract.execution_features(callable: inherited)).not_to include(feature)
  end

  it 'keeps typed controls out of the legacy Params carrier' do
    format = canonical::ResponseFormat.build(type: :json_schema, schema: { type: 'object' })
    request = canonical::Request.build(params: canonical::Params.build(temperature: 0.1), response_format: format)
    expect(request.response_format).to eq(format)
    expect(request.params.response_format).to be_nil
  end

  it 'validates the typed value before a renderer or transport is reached' do
    format = canonical::ResponseFormat.build(type: :json_schema, schema: {}, name: "bad\nname")
    expect { provider.validate_response_format!(model:, response_format: format) }
      .to raise_error(Legion::Extensions::Llm::Errors::InvalidResponseFormat)
  end

  it 'retains first-class refusal and projects it only at the compatibility edge' do
    response = canonical::Response.build(text: 'declined', stop_reason: :refusal)
    expect(response.refusal).to eq('declined')
    baseline = Legion::Extensions::Llm::Compatibility::Completion.project_response(response:, profile: :baseline)
    expect([baseline.text, baseline.stop_reason]).to eq(['declined', :error])
    modern = Legion::Extensions::Llm::Compatibility::Completion.project_response(response:, profile: :response_format)
    expect(modern).to equal(response)
  end

  it 'does not infer refusal from ordinary prose' do
    response = canonical::Response.build(text: 'I cannot help', stop_reason: :end_turn)
    expect(response.refusal).to be_nil
    expect(response.stop_reason).to eq(:end_turn)
  end
end
