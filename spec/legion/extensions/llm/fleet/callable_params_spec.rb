# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Fleet::CallableParams do
  include described_class

  it 'preserves rehydrated params and leaves named controls outside them' do
    params = Legion::Extensions::Llm::Canonical::Params.build(top_p: 0.8)
    options = { params: params, tools: {}, headers: {}, schema: {}, tool_prefs: {}, thinking: nil }
    expect(completion_kwargs(**options)).to eq(options)
    expect(completion_kwargs(**options)[:params]).to equal(params)
  end

  it 'folds explicit controls into a new Params without mutating the input' do
    params = { temperature: 0.5, top_p: 0.8 }.freeze
    expect(completion_kwargs(params: params, temperature: 0.2)[:params]).to eq(Legion::Extensions::Llm::Canonical::Params.build(temperature: 0.2, top_p: 0.8))
  end

  it 'keeps embedding parameters as a hash' do
    options = { dimensions: 64, encoding_format: 'float' }
    expect(split_fleet_kwargs(options: options, named_keys: %i[dimensions headers])).to eq([{ dimensions: 64 }, { encoding_format: 'float' }])
  end
end
