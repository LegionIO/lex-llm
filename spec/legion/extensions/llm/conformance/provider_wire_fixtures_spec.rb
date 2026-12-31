# frozen_string_literal: true

require 'spec_helper'
require_relative 'conformance'

module SpecSupport
  # Exercises the real shared wire renderer/parser, not an echo-wire parser.
  class WireFixtureProvider < Legion::Extensions::Llm::Provider
    include Legion::Extensions::Llm::Provider::OpenAICompatible

    def api_base = 'https://wire.example'
    def capabilities = { provider: 'wire' }

    def render_request(request)
      payload = render_payload(request.messages, tools: request.tools, model: request.metadata[:model], stream: request.stream,
                                                 schema: nil, thinking: request.thinking, params: request.params,
                                                 tool_prefs: { choice: request.tool_choice })
      payload[:messages].unshift({ role: 'system', content: request.system }) if request.system
      payload
    end

    def parse_response(wire)
      parsed = parse_completion_response(Faraday::Response.new(body: wire))
      wire.key?('error') ? parsed.with(stop_reason: :error, metadata: { error: wire.fetch('error') }) : parsed
    end

    def parse_chunk(wire)
      return Legion::Extensions::Llm::Canonical::Chunk.error_chunk(error: wire.fetch('error'), request_id: nil) if wire.key?('error')

      build_chunk(wire)
    end

    def initialize(**)
      super(Legion::Extensions::Llm.config)
    end
  end
end

RSpec.describe SpecSupport::WireFixtureProvider do
  def wire_cases(**)
    Canonical::Conformance.fixture('openai_provider_wire').transform_values do |entry|
      { wire: entry.fetch('wire'), expected: entry.fetch('expected').transform_keys(&:to_sym) }
    end
  end

  def run_contract(cases:, **)
    outer_example = RSpec.current_example
    group = RSpec::Core::ExampleGroup.describe('isolated provider wire contract')
    RSpec.world.example_groups.delete(group)
    group.it_behaves_like 'a canonical provider translator', SpecSupport::WireFixtureProvider, wire_fixtures: cases
    reporter = RSpec::Core::Reporter.new(RSpec::Core::Configuration.new)
    result = group.run(reporter)
    [result, group.descendants.flat_map(&:examples).filter_map { |example| example.execution_result.exception }]
  ensure
    RSpec.current_example = outer_example
  end

  it 'runs every existing assertion against actual wire and independent canonical expectations' do
    result, failures = run_contract(cases: wire_cases)
    expect(failures.map(&:message)).to eq([])
    expect(result).to be(true)
  end

  it 'rejects a wrong expected value instead of learning it from the parser' do
    cases = wire_cases
    cases.fetch('canonical_simple_text_response').fetch(:expected)[:text] = 'incorrect oracle'
    result, failures = run_contract(cases: cases)
    expect(result).to be(false)
    expect(failures).not_to be_empty
  end

  it 'rejects a dropped supported reasoning signature' do
    cases = wire_cases
    cases.fetch('canonical_thinking_response').fetch(:wire).fetch('choices').first.fetch('message').delete('reasoning_signature')
    result, failures = run_contract(cases: cases)
    expect(result).to be(false)
    expect(failures).not_to be_empty
  end

  it 'rejects a dropped supported reasoning token count' do
    cases = wire_cases
    cases.fetch('canonical_thinking_response').fetch(:wire).fetch('usage').fetch('completion_tokens_details').delete('reasoning_tokens')
    result, failures = run_contract(cases: cases)
    expect(result).to be(false)
    expect(failures).not_to be_empty
  end

  it 'checks explicitly absent unsupported signatures and counts without skipping examples' do
    cases = wire_cases
    thinking = cases.fetch('canonical_thinking_response')
    thinking.fetch(:wire).fetch('choices').first.fetch('message').delete('reasoning_signature')
    thinking.fetch(:wire).fetch('usage').fetch('completion_tokens_details').delete('reasoning_tokens')
    thinking.fetch(:expected).fetch(:thinking)['signature'] = nil
    thinking.fetch(:expected).fetch(:usage)['thinking_tokens'] = nil
    stream = cases.fetch('canonical_streaming_thinking_chunks')
    stream.fetch(:wire).first.fetch('choices').first.fetch('delta').delete('reasoning_signature')
    stream.fetch(:expected).fetch(:chunks).first['signature'] = nil
    result, failures = run_contract(cases: cases)
    expect(failures.map(&:message)).to eq([])
    expect(result).to be(true)
  end

  it 'rejects missing and unknown fixture cases' do
    [wire_cases.except('canonical_empty_response'), wire_cases.merge('extra_case' => {})].each do |cases|
      result, failures = run_contract(cases: cases)
      expect(result).to be(false)
      expect(failures.map(&:message)).to include(a_string_matching(/exactly the nine/))
    end
  end
end
