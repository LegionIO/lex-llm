# frozen_string_literal: true

require 'spec_helper'
require_relative '../conformance/conformance'

RSpec.describe Legion::Extensions::Llm::Canonical::Chunk do
  let(:type_class) { described_class }
  let(:auto_generated_members) { [:timestamp] }
  let(:type_source) do
    {
      request_id: 'req_1',
      conversation_id: 'conv_1',
      exchange_id: 'exch_1',
      index: 3,
      type: 'text_delta',
      delta: 'hello',
      metadata: { origin: 'provider' }
    }
  end

  it_behaves_like 'a canonical type'

  describe 'G20d — produce side strict, consume side lenient' do
    it 'produces valid CHUNK_TYPES via the named factories' do
      expect(described_class.text_delta(delta: 'x', request_id: 'r').type).to eq(:text_delta)
      expect(described_class.thinking_delta(delta: 'x', request_id: 'r').type).to eq(:thinking_delta)
      expect(described_class.tool_call_delta(tool_call: { id: 'i' }, request_id: 'r').type).to eq(:tool_call_delta)
      expect(described_class.usage_chunk(usage: Legion::Extensions::Llm::Canonical::Usage.build(input_tokens: 1),
                                         request_id: 'r').type).to eq(:usage)
      expect(described_class.done(request_id: 'r').type).to eq(:done)
      expect(described_class.error_chunk(error: 'boom', request_id: 'r').type).to eq(:error)
    end

    it 'the generic produce path validates type against CHUNK_TYPES' do
      expect { described_class.build(type: :bogus, request_id: 'r') }
        .to raise_error(ArgumentError, /Invalid type: :bogus/)
      expect(described_class.build(type: 'usage', request_id: 'r').type).to eq(:usage)
    end

    it 'consume passes unknown types through unchanged (ignore-unknown on consume)' do
      chunk = described_class.from_hash(type: 'weird_custom_type', delta: 'x')
      expect(chunk.type).to eq(:weird_custom_type)
    end

    it 'H1: .new validates member shapes (type is String|Symbol, never a Hash)' do
      expect { described_class.new(type: { not: :a_type }, request_id: 'r') }
        .to raise_error(ArgumentError, /type expected String or Symbol, got Hash/)
      expect(described_class.new(type: 'text_delta', request_id: 'r').type).to eq(:text_delta)
    end
  end

  describe '.tool_progress' do
    it 'lets a stream consumer check every provider chunk, starting with a thinking delta' do
      chunks = [
        described_class.thinking_delta(delta: 'x', request_id: 'r'),
        described_class.text_delta(delta: 'answer', request_id: 'r'),
        described_class.tool_call_delta(tool_call: { id: 'c', name: 'lookup' }, request_id: 'r'),
        described_class.usage_chunk(usage: { input_tokens: 1 }, request_id: 'r'),
        described_class.done(request_id: 'r', stop_reason: :end_turn),
        described_class.error_chunk(error: 'interrupted', request_id: 'r')
      ]

      expect(chunks.map(&:tool_progress?)).to all(be(false))
    end

    it 'keeps the executing call and its progress distinct from generated content and results across the wire' do
      chunk = described_class.tool_progress(
        request_id: 'req', tool_call_id: 'call', delta: 'Preparing turn 2', index: 1,
        conversation_id: 'conv', exchange_id: 'exch', metadata: { turn: 2 }
      )
      restored = described_class.from_hash(Legion::JSON.load(Legion::JSON.dump(chunk)))
      expect(restored).to be_tool_progress
      expect(restored.to_h.except(:timestamp)).to eq(chunk.to_h.except(:timestamp))
      expect(restored.item_id).to eq('call')
      expect(restored).not_to be_content
      expect(restored.tool_call).to be_nil
    end

    it 'requires a request, tool call and display message on every construction path' do
      fields = { type: :tool_progress, request_id: 'req', item_id: 'call', delta: 'Working' }
      %i[request_id item_id delta].each do |key|
        expect { described_class.build(**fields.except(key)) }.to raise_error(ArgumentError, /#{key}/)
        expect { described_class.from_hash(fields.merge(key => ' ')) }.to raise_error(ArgumentError, /#{key}/)
      end
      expect { described_class.new(**fields, tool_call: { result: 'done' }) }.to raise_error(ArgumentError, /tool_progress/)
      expect { described_class.build(**fields, stop_reason: :end_turn) }.to raise_error(ArgumentError, /tool_progress/)
      expect { described_class.tool_progress(request_id: 'req', tool_call_id: 'call', delta: 'Working', usage: {}) }
        .to raise_error(ArgumentError, /tool_progress/)
      expect { described_class.from_hash(fields.merge(signature: 'sig')) }.to raise_error(ArgumentError, /tool_progress/)
    end
  end

  describe 'O03a — no finish_reason alias' do
    it 'does not translate finish_reason (it folds into metadata)' do
      chunk = described_class.from_hash(type: 'done', stop_reason: nil, finish_reason: 'stop')
      expect(chunk.stop_reason).to be_nil
      expect(chunk.metadata).to eq(finish_reason: 'stop')
    end
  end

  describe 'nested member normalization (L2)' do
    it 'normalizes Hash usage and tool_call fragments' do
      chunk = described_class.from_hash(
        type: 'usage',
        usage: { input_tokens: 5 },
        tool_call: { id: 'i1', name: 'f', arguments: '{"a"', index: 0 }
      )
      expect(chunk.usage).to be_a(Legion::Extensions::Llm::Canonical::Usage)
      expect(chunk.usage.input_tokens).to eq(5)
      expect(chunk.tool_call).to eq(id: 'i1', name: 'f', arguments: '{"a"', index: 0)
    end

    it 'raises on wrong-class nested members' do
      expect { described_class.from_hash(type: 'usage', usage: 'nope') }
        .to raise_error(ArgumentError, /usage expected Hash, got String/)
      expect { described_class.build(tool_call: 42, type: :tool_call_delta, request_id: 'r') }
        .to raise_error(ArgumentError, /tool_call expected Hash \| .+ToolCall, got Integer/)
    end
  end

  describe 'T4 — signature and usage survive the wire' do
    it 'survives build → to_h → JSON → from_hash' do
      chunk = described_class.thinking_delta(delta: 'hmm', request_id: 'r', signature: 'sig-9')
      wire = Legion::JSON.load(Legion::JSON.dump(chunk.to_h))
      round_tripped = described_class.from_hash(wire)
      expect(round_tripped.signature).to eq('sig-9')
      expect(round_tripped.delta).to eq('hmm')
      expect(round_tripped.type).to eq(:thinking_delta)
    end
  end

  it 'auto-stamps timestamp when absent and exposes the predicates' do
    chunk = described_class.text_delta(delta: 'x', request_id: 'r')
    expect(chunk.timestamp).to be_a(Time)
    expect(chunk.text_delta?).to be(true)
    expect(chunk.content?).to be(true)
    expect(described_class.done(request_id: 'r').done?).to be(true)
    expect(described_class.error_chunk(error: 'e', request_id: 'r').metadata[:error]).to eq('e')
  end
end
