# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Canonical::ResponseFormat do
  let(:invalid) { Legion::Extensions::Llm::Errors::InvalidResponseFormat }

  it 'preserves the baseline contract and registers the additive value' do
    expect(Legion::Extensions::Llm::Canonical::CONTRACT_VERSION).to eq('1.0.0')
    expect(Legion::Extensions::Llm::Canonical.types).to include(described_class)
  end

  it 'accepts text and JSON-object modes without schema controls' do
    %i[text json_object].each do |type|
      expect(described_class.build(type:).type).to eq(type)
      %i[schema name description strict].each do |member|
        expect { described_class.build(type:, **{ member => false }) }.to raise_error(invalid)
      end
    end
  end

  it 'requires a schema object, including accepting the empty schema' do
    expect { described_class.build(type: :json_schema) }.to raise_error(invalid)
    format = described_class.build(type: :json_schema, schema: {})
    expect(format.schema).to eq({})
    expect(format.name).to eq('response')
    expect(format.strict).to be_nil
  end

  it 'retains strict nil false and true and protocol-neutral identity exactly' do
    [nil, false, true].each do |strict|
      format = described_class.build(type: :json_schema, schema: {}, name: '名前 / exact', description: '', strict:)
      expect(format.strict).to eq(strict)
      expect(format.name).to eq('名前 / exact')
      expect(format.description).to eq('')
    end
  end

  it 'copies freezes and preserves schema keys refs enums and nonsemantic metadata' do
    schema = { type: 'object', properties: { password: { enum: ['秘密', false, nil] }, token: {}, schema: {} },
               '$defs' => { local: { type: 'string' } }, '$ref' => '#/$defs/local' }
    format = described_class.build(type: :json_schema, schema:, metadata: { future: { strcit: true } })
    schema[:properties][:password][:enum] << 'later'
    expect(format.schema['properties'].keys).to eq(%w[password token schema])
    expect(format.schema['properties']['password']['enum']).to eq(['秘密', false, nil])
    expect(format.schema['$ref']).to eq('#/$defs/local')
    expect(format.metadata).to eq('future' => { 'strcit' => true })
    expect { format.schema['properties']['token']['changed'] = true }.to raise_error(FrozenError)
  end

  it 'rejects cycles duplicate spellings and executable or non-JSON values' do
    cycle = {}
    cycle[:self] = cycle
    [cycle, { name: 1, 'name' => 2 }, { value: Float::INFINITY }, { value: Float::NAN },
     { value: Object.new }, { value: -> { true } }, { value: "\xFF".b.force_encoding(Encoding::UTF_8) }].each do |schema|
      expect { described_class.build(type: :json_schema, schema:) }.to raise_error(invalid)
    end
  end

  it 'rejects unknown controls on every public construction path' do
    %i[strcit future_required].each do |key|
      expect { described_class.new(type: :text, **{ key => true }) }.to raise_error(ArgumentError)
      expect { described_class.build(type: :text, **{ key => true }) }.to raise_error(ArgumentError)
      expect { described_class.build(type: :text).with(**{ key => true }) }.to raise_error(ArgumentError)
      expect { described_class.from_hash(type: :text, key => true) }.to raise_error(invalid)
    end
    expect { described_class.from_hash(nil) }.to raise_error(invalid)
    expect { described_class.from_hash(type: :text, 'type' => :text) }.to raise_error(invalid)
    expect { described_class.from_hash(type: :json_schema, json_schema: { schema: {} }) }.to raise_error(invalid)
  end

  it 'round trips through real Legion JSON and validates with replacements' do
    format = described_class.new(type: :json_schema, schema: { properties: { token: { type: 'string' } } }, strict: false)
    restored = described_class.from_hash(Legion::JSON.load(Legion::JSON.dump(format)))
    explicit_json = described_class.from_hash(Legion::JSON.load(format.to_json))
    expect(explicit_json).to eq(format)
    expect(restored).to eq(format)
    expect(format.as_json).to eq(format.to_h)
    expect(format.with(strict: true).strict).to be(true)
    expect { format.with(schema: nil) }.to raise_error(invalid)
  end
end
