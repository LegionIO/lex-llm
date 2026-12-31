# frozen_string_literal: true

# Shared examples for canonical provider translator conformance.
#
# Every provider translator must implement:
#   - render_request(canonical_request) => wire Hash
#   - parse_response(wire_hash) => Canonical::Response
#   - parse_chunk(raw_chunk) => Canonical::Chunk | Array<Canonical::Chunk> | nil
#   - capabilities => Hash
#
# Usage:
#   it_behaves_like 'a canonical provider translator', MyTranslatorClass

RSpec.shared_examples 'a canonical provider translator' do |translator_class, options = {}|
  let(:translator) { translator_class.new }
  define_method(:provider_fixture_options) { options }
  let(:canonical) { Legion::Extensions::Llm::Canonical }
  let(:conformance) { Canonical::Conformance }

  def provider_wire_fixtures(**)
    raise ArgumentError, 'unknown provider fixture option' unless (provider_fixture_options.keys - [:wire_fixtures]).empty?

    supplied = provider_fixture_options[:wire_fixtures]
    return nil if supplied.nil?

    names = %w[
      canonical_simple_text_response canonical_tool_use_response canonical_thinking_response
      canonical_error_response canonical_empty_response canonical_streaming_text_chunks
      canonical_streaming_thinking_chunks canonical_streaming_tool_call_chunks canonical_streaming_error_chunks
    ]
    raise ArgumentError, 'wire_fixtures must supply exactly the nine documented provider cases' unless supplied.is_a?(Hash) && supplied.keys.sort == names.sort

    supplied.each_value do |entry|
      raise ArgumentError, 'each provider fixture must contain exactly wire and expected' unless entry.is_a?(Hash) && entry.keys.sort == %i[expected wire]
    end
    supplied
  end

  # Only the echo self-test uses Canonical as its wire dialect. Provider cases
  # supply literal wire and independent expected Canonical data together.
  def provider_fixture(name:, **)
    return provider_wire_fixtures.fetch(name) if provider_wire_fixtures

    expected = conformance.fixture_symbolized(name)
    wire = expected.key?(:chunks) ? conformance.fixture(name).fetch('chunks') : expected
    { wire: wire, expected: expected }
  end

  def expected_provider_chunks(name:, **)
    expected = provider_fixture(name: name).fetch(:expected)
    raise ArgumentError, 'expected streaming fixture must contain exactly chunks' unless (expected.is_a?(Hash) && expected.keys == [:chunks]) || !provider_wire_fixtures

    expected.fetch(:chunks).map do |chunk|
      unless chunk.is_a?(Hash) && (chunk.keys.map(&:to_sym) - canonical::Chunk.members).empty? && (chunk.key?(:type) || chunk.key?('type'))
        raise ArgumentError, 'expected chunks must contain a type and only Canonical members'
      end

      canonical::Chunk.from_hash(chunk)
    end
  end

  def parsed_provider_chunks(name:, **)
    wire = provider_fixture(name: name).fetch(:wire)
    raise ArgumentError, 'streaming wire fixture must be an Array' unless wire.is_a?(Array)

    parsed = wire.flat_map do |frame|
      result = translator.parse_chunk(frame)
      if result.nil?
        []
      else
        (result.is_a?(Array) ? result : [result])
      end
    end
    expected = expected_provider_chunks(name: name)
    expect(parsed).to all(be_a(canonical::Chunk))
    expect(parsed.length).to eq(expected.length)
    parsed.zip(expected).each do |actual, oracle|
      expect(Legion::JSON.load(Legion::JSON.dump(actual.to_h.except(:timestamp))))
        .to eq(Legion::JSON.load(Legion::JSON.dump(oracle.to_h.except(:timestamp))))
    end
    parsed
  end

  describe '#capabilities' do
    it 'returns a Hash' do
      expect(translator.capabilities).to be_a(Hash)
    end

    it 'includes a :provider key' do
      expect(translator.capabilities).to have_key(:provider)
      expect(translator.capabilities[:provider]).to be_a(String)
    end
  end

  describe '#render_request' do
    context 'with a simple text request' do
      let(:canonical_req) do
        canonical::Request.from_hash(conformance.fixture_symbolized('canonical_simple_text_request'))
      end

      it 'renders a non-empty wire payload' do
        wire = translator.render_request(canonical_req)
        expect(wire).to be_a(Hash)
        expect(wire).not_to be_empty
      end

      it 'includes model or messages' do
        wire = translator.render_request(canonical_req)
        expect(wire.keys & %i[model messages]).not_to be_empty
      end

      it 'preserves message content' do
        wire = translator.render_request(canonical_req)
        wire_str = wire.to_s
        expect(wire_str).to include('how are you')
      end
    end

    context 'with a system prompt' do
      let(:canonical_req) do
        canonical::Request.from_hash(conformance.fixture_symbolized('canonical_system_prompt_request'))
      end

      it 'renders the system prompt in provider-appropriate format' do
        wire = translator.render_request(canonical_req)
        wire_str = wire.to_s.downcase
        expect(wire_str).to match(/helpful|haiku/)
      end
    end

    context 'with parameter mapping' do
      let(:canonical_req) do
        canonical::Request.from_hash(conformance.fixture_symbolized('canonical_params_mapping_request'))
      end

      it 'renders params in provider-appropriate format' do
        wire = translator.render_request(canonical_req)
        expect(wire).to be_a(Hash)
        wire_str = wire.to_s
        expect(wire_str).to match(/[0-9]+/)
      end
    end

    context 'with tools defined' do
      let(:canonical_req) do
        canonical::Request.from_hash(conformance.fixture_symbolized('canonical_tools_request'))
      end

      it 'renders tools in provider format' do
        wire = translator.render_request(canonical_req)
        wire_str = wire.to_s.downcase
        expect(wire_str).to include('get_weather')
      end

      it 'includes tool parameters' do
        wire = translator.render_request(canonical_req)
        wire_str = wire.to_s.downcase
        expect(wire_str).to include('location')
      end
    end

    context 'with tool results continuation (multi-turn)' do
      let(:canonical_req) do
        canonical::Request.from_hash(
          conformance.fixture_symbolized('canonical_tool_results_continuation_request')
        )
      end

      it 'renders the full conversation history' do
        wire = translator.render_request(canonical_req)
        wire_str = wire.to_s.downcase
        expect(wire_str).to include('weather')
      end

      it 'renders mixed client and registry tool calls' do
        wire = translator.render_request(canonical_req)
        wire_str = wire.to_s.downcase
        expect(wire_str).to include('get_weather')
        expect(wire_str).to include('summarize')
      end
    end

    context 'with thinking enabled' do
      let(:canonical_req) do
        canonical::Request.from_hash(conformance.fixture_symbolized('canonical_thinking_request'))
      end

      it 'renders thinking configuration' do
        wire = translator.render_request(canonical_req)
        wire_str = wire.to_s.downcase
        expect(wire_str).to match(/think|reason|budget|effort/)
      end
    end

    context 'with streaming request' do
      let(:canonical_req) do
        canonical::Request.from_hash(
          conformance.fixture_symbolized('canonical_simple_text_request').merge({ 'stream' => true })
        )
      end

      it 'renders with streaming indicator' do
        wire = translator.render_request(canonical_req)
        wire_str = wire.to_s.downcase
        expect(wire_str).to include('stream')
      end
    end
  end

  # parse_response: tests translator.parse_response(wire_hash) => Canonical::Response
  # For self-test (echo translator), wire == canonical-form (symbolized).
  # Real provider translators convert provider-specific wire format to canonical.
  describe '#parse_response' do
    let(:wire_response) { provider_fixture(name: fixture_name).fetch(:wire) }

    def expected_response(**)
      expected = provider_fixture(name: fixture_name).fetch(:expected)
      raise ArgumentError, 'expected response must contain only Canonical response members' unless expected.is_a?(Hash) && (expected.keys.map(&:to_sym) - canonical::Response.members).empty?

      canonical::Response.from_hash(expected)
    end

    def parse_provider_response(wire:, **)
      actual = translator.parse_response(wire)
      expect(actual).to be_a(canonical::Response)
      expect(Legion::JSON.load(Legion::JSON.dump(actual)))
        .to eq(Legion::JSON.load(Legion::JSON.dump(expected_response)))
      actual
    end

    context 'with a simple text response' do
      let(:fixture_name) { 'canonical_simple_text_response' }

      it 'returns a Canonical::Response' do
        response = parse_provider_response(wire: wire_response)
        expect(response).to be_a(canonical::Response)
      end

      it 'preserves text content' do
        response = parse_provider_response(wire: wire_response)
        expect(response.text).to eq("I'm doing well, thank you for asking!")
      end

      it 'sets stop_reason' do
        response = parse_provider_response(wire: wire_response)
        expect(response.stop_reason).to eq(:end_turn)
      end

      it 'includes usage data' do
        response = parse_provider_response(wire: wire_response)
        expect(response.usage).to be_a(canonical::Usage)
        expect(response.usage.input_tokens).to eq(12)
        expect(response.usage.output_tokens).to eq(10)
      end
    end

    context 'with a tool use response' do
      let(:fixture_name) { 'canonical_tool_use_response' }

      it 'parses tool calls correctly' do
        response = parse_provider_response(wire: wire_response)
        expect(response).to be_a(canonical::Response)
        expect(response.tool_call?).to be true
        expect(response.tool_calls).to be_an(Array)
        expect(response.tool_calls.first).to be_a(canonical::ToolCall)
        expect(response.stop_reason).to eq(:tool_use)
      end

      it 'preserves tool call arguments as a Hash' do
        response = parse_provider_response(wire: wire_response)
        args = response.tool_calls.first.arguments
        expect(args).to be_a(Hash)
        expect(args.transform_keys(&:to_sym)[:location]).to eq('San Francisco, CA')
      end

      it 'has no text when response is tool-only' do
        response = parse_provider_response(wire: wire_response)
        expect(response.text).to eq('')
      end
    end

    context 'with thinking response' do
      let(:fixture_name) { 'canonical_thinking_response' }

      it 'parses thinking content and signature' do
        response = parse_provider_response(wire: wire_response)
        expect(response.thinking).to be_a(canonical::Thinking)
        expect(response.thinking.content).to include('quantum')
        expect(response.thinking.signature).to eq(expected_response.thinking.signature)
        expect(response.thinking.signature).to be_a(String) unless expected_response.thinking.signature.nil?
      end

      it 'preserves thinking tokens in usage' do
        response = parse_provider_response(wire: wire_response)
        expect(response.usage).to be_a(canonical::Usage)
        expect(response.usage.thinking_tokens).to eq(expected_response.usage.thinking_tokens)
      end
    end

    context 'with error response' do
      let(:fixture_name) { 'canonical_error_response' }

      it 'parses error responses without crashing' do
        response = parse_provider_response(wire: wire_response)
        expect(response).to be_a(canonical::Response)
        expect(response.error?).to be true
        expect(response.stop_reason).to eq(:error)
      end

      it 'preserves error metadata' do
        response = parse_provider_response(wire: wire_response)
        expect(response.metadata).to have_key(:error)
      end
    end

    context 'with empty response' do
      let(:fixture_name) { 'canonical_empty_response' }

      it 'handles empty responses gracefully' do
        response = parse_provider_response(wire: wire_response)
        expect(response).to be_a(canonical::Response)
        expect(response.text).to eq('')
        expect(response.tool_calls).to eq([])
      end
    end
  end

  describe '#parse_chunk' do
    let(:parsed_chunks) { parsed_provider_chunks(name: fixture_name) }

    def expected_chunks(**)
      expected_provider_chunks(name: fixture_name)
    end

    context 'with text delta chunks' do
      let(:fixture_name) { 'canonical_streaming_text_chunks' }

      it 'parses text delta chunks' do
        parsed = parsed_chunks.find(&:text_delta?)
        expect(parsed).to be_a(canonical::Chunk)
        expect(parsed.type).to eq(:text_delta)
        expect(parsed.delta).to be_a(String)
      end

      it 'parses the done chunk' do
        parsed = parsed_chunks.find(&:done?)
        expect(parsed).to be_a(canonical::Chunk)
        expect(parsed.type).to eq(:done)
        expect(parsed.stop_reason).to eq(:end_turn)
      end
    end

    context 'with thinking delta chunks' do
      let(:fixture_name) { 'canonical_streaming_thinking_chunks' }

      it 'parses thinking delta chunks' do
        parsed = parsed_chunks.find(&:thinking_delta?)
        expect(parsed).to be_a(canonical::Chunk)
        expect(parsed.type).to eq(:thinking_delta)
      end

      it 'preserves signature on thinking deltas' do
        expected = expected_chunks.select(&:thinking_delta?).map(&:signature)
        actual = parsed_chunks.select(&:thinking_delta?).map(&:signature)
        expect(actual).to eq(expected)
        expect(actual.compact).to all(be_a(String))
      end
    end

    context 'with tool call delta chunks' do
      let(:fixture_name) { 'canonical_streaming_tool_call_chunks' }

      it 'parses tool call delta chunks' do
        parsed = parsed_chunks.find(&:tool_call_delta?)
        expect(parsed).to be_a(canonical::Chunk)
        expect(parsed.type).to eq(:tool_call_delta)
      end

      it 'preserves tool call identity across chunks' do
        tool_chunks = parsed_chunks.select(&:tool_call_delta?)
        ids = tool_chunks.map { |chunk| chunk.tool_call.is_a?(Hash) ? (chunk.tool_call[:id] || chunk.tool_call['id']) : chunk.tool_call&.id }
        expect(ids.uniq.length).to eq(1)
      end
    end

    context 'with error chunk' do
      let(:fixture_name) { 'canonical_streaming_error_chunks' }

      it 'parses error chunks' do
        parsed = parsed_chunks.find(&:error?)
        expect(parsed).to be_a(canonical::Chunk)
        expect(parsed.type).to eq(:error)
        expect(parsed.error?).to be true
      end
    end
  end

  describe 'stop_reason mapping' do
    let(:matrix) { conformance.fixture_symbolized('canonical_stop_reason_matrix') }

    it 'maps all canonical stop reasons' do
      canonical::Response::STOP_REASONS.each do |reason|
        resp = canonical::Response.build(stop_reason: reason, text: 'test')
        expect(resp.stop_reason).to eq(reason)
      end
    end

    it 'rejects invalid stop reasons' do
      expect { canonical::Response.build(stop_reason: :invalid_reason, text: 'test') }
        .to raise_error(ArgumentError, /Invalid stop_reason/)
    end
  end

  describe 'round-trip consistency' do
    it 'accumulated chunks equal non-streaming response for text' do
      chunks = parsed_provider_chunks(name: 'canonical_streaming_text_chunks')

      accumulated_text = ''
      final_stop_reason = nil

      chunks.each do |chunk|
        case chunk.type
        when :text_delta
          accumulated_text += chunk.delta
        when :done
          final_stop_reason = chunk.stop_reason
        end
      end

      expect(accumulated_text).to eq('Hello, world! How can I help you today?')
      expect(final_stop_reason).to eq(:end_turn)
    end

    it 'accumulated chunks equal non-streaming response for thinking + text' do
      chunks = parsed_provider_chunks(name: 'canonical_streaming_thinking_chunks')

      accumulated_thinking = ''
      accumulated_text = ''
      final_stop_reason = nil
      final_signature = nil

      chunks.each do |chunk|
        case chunk.type
        when :thinking_delta
          accumulated_thinking += chunk.delta
          final_signature = chunk.signature if chunk.signature
        when :text_delta
          accumulated_text += chunk.delta
        when :done
          final_stop_reason = chunk.stop_reason
        end
      end

      expect(accumulated_thinking).not_to be_empty
      expect(accumulated_text).not_to be_empty
      expected_signature = expected_provider_chunks(name: 'canonical_streaming_thinking_chunks').filter_map(&:signature).last
      expect(final_signature).to eq(expected_signature)
      expect(final_signature).to be_a(String) unless expected_signature.nil?
      expect(final_stop_reason).to eq(:end_turn)
    end
  end
end
