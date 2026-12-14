# frozen_string_literal: true

require 'spec_helper'
require 'support/ssot_registry_helpers'

RSpec.describe Legion::Extensions::Llm::Inventory::Registry do
  include SsotRegistryHelpers

  before { registry.reset! }
  after { registry.reset! }

  it 'overrides operator feature claims with the actual callable declaration' do
    key = instance_key(instance: 'baseline-format')
    callable = fake_callable
    coordinator = probe_coordinator(key)
    claim_and_activate(key:, callable:, coordinator:,
                       metadata: { execution_features: ['canonical_response_format.v1'] })
    lane = registry.snapshot.instance(instance_key: key).lanes_by_id.values.first
    expect(lane.metadata[:execution_features]).to eq([])
  end

  it 'captures concrete declarations immutably in existing lane metadata' do
    key = instance_key(instance: 'typed-format')
    callable = fake_callable
    features = ['canonical_response_format.v1']
    callable.define_singleton_method(:execution_features) { features }
    coordinator = probe_coordinator(key)
    claim_and_activate(key:, callable:, coordinator:, metadata: { execution_features: [] })
    lane = registry.snapshot.instance(instance_key: key).lanes_by_id.values.first
    features.clear
    expect(lane.metadata[:execution_features]).to eq(['canonical_response_format.v1'])
    expect(lane.metadata[:execution_features]).to be_frozen
  end
end
