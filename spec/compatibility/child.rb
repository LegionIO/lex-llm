# frozen_string_literal: true

# Load the released core and provider gems through Bundler before touching any
# responder or shared implementation. Each profile is a fresh Ruby process.
require 'legion/llm'
require 'legion/crypt'
require 'legion/extensions/llm'
require 'legion/extensions/llm/canonical'
require 'legion/extensions/llm/fleet/protocol'
require 'legion/extensions/llm/fleet/provider_responder'
require 'legion/extensions/llm/vllm'
require 'legion/extensions/llm/anthropic'
require 'legion/extensions/llm/bedrock'
require 'legion/json'

PROFILE = ENV.fetch('LEX_LLM_COMPAT_PROFILE')
SHARED_PROFILE = PROFILE.delete_prefix('openai-')
OPENAI_PROFILE = PROFILE.start_with?('openai-')
OUTPUT = ENV.fetch('LEX_LLM_COMPAT_OUTPUT')
require 'legion/extensions/llm/openai' if OPENAI_PROFILE

EXPECTED = {
  'legion-llm' => '0.16.40',
  'lex-llm' => %w[candidate rollback].include?(SHARED_PROFILE) ? '0.9.0' : '0.8.12',
  'lex-llm-vllm' => '0.4.9',
  'lex-llm-anthropic' => '0.3.9',
  'lex-llm-bedrock' => '0.5.10'
}.tap { |versions| versions['lex-llm-openai'] = '0.6.7' if OPENAI_PROFILE }.freeze

class CapturedTransport
  Response = Struct.new(:body, :status, keyword_init: true)
  Options = Struct.new(:on_data)
  Request = Struct.new(:headers, :options)

  attr_reader :posts

  def initialize(body, stream_body: nil)
    @body = body
    @stream_body = stream_body
    @posts = []
  end

  def post(path, payload)
    @posts << { path:, payload: Marshal.load(Marshal.dump(payload)) }
    request = Request.new({}, Options.new)
    yield request if block_given?
    callback = request.options.on_data
    callback.call(@stream_body, nil) if callback && @stream_body
    Response.new(body: Marshal.load(Marshal.dump(@body)), status: 200)
  end

  def close = nil
end

class CapturedReplyExchange
  attr_reader :publishes

  def initialize
    @publishes = []
  end

  def publish(payload, **options)
    @publishes << { payload:, options: }
  end
end

class CapturedReplyChannel
  attr_reader :default_exchange

  def initialize
    @default_exchange = CapturedReplyExchange.new
  end
end

COMPAT_REPLY_CHANNEL = CapturedReplyChannel.new
Legion::Extensions::Llm::Transport::Messages::FleetResponse.send(:define_method, :channel) do
  COMPAT_REPLY_CHANNEL
end
Legion::Extensions::Llm::Transport::Messages::FleetError.send(:define_method, :channel) do
  COMPAT_REPLY_CHANNEL
end
Legion::Extensions::Llm::Transport::Messages::FleetResponse.send(:define_method, :encrypt?) { false }
Legion::Extensions::Llm::Transport::Messages::FleetError.send(:define_method, :encrypt?) { false }

def loaded_versions
  EXPECTED.to_h do |name, version|
    actual = Gem.loaded_specs.fetch(name).version.to_s
    raise "#{name}: expected #{version}, loaded #{actual}" unless actual == version

    [name, actual]
  end
end

def canonical_message
  Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'compatibility fixture')
end

def fixture_registry(payload, calls:)
  callable = Object.new
  callable.define_singleton_method(:chat) do |messages, model:, **|
    calls[:count] += 1
    Legion::Extensions::Llm::Canonical::Response.build(text: "#{model}:#{messages.first.text}", model:)
  end
  instance_key = Legion::Extensions::Llm::Inventory::Identity::InstanceKey.new(
    provider_family: 'vllm', instance_id: 'fixture'
  )
  handle = Object.new
  record = Struct.new(:availability, :instance_key, :callable_handle).new(
    Struct.new(:state).new(:available), instance_key, handle
  )
  lane = Struct.new(:lane_id, :instance_key, :callable_handle, :operation, :model).new(
    payload.fetch(:offering_id), instance_key, handle, :chat, 'fixture-model'
  )
  snapshot = Object.new
  snapshot.define_singleton_method(:instance) { |instance_key:| instance_key == record.instance_key ? record : nil }
  snapshot.define_singleton_method(:lane) { |lane_id:| lane_id == lane.lane_id ? lane : nil }
  registry = Object.new
  registry.define_singleton_method(:snapshot) { snapshot }
  registry.define_singleton_method(:acquire) do |callable_handle:|
    raise 'unexpected callable handle' unless callable_handle.equal?(handle)

    Struct.new(:callable) do
      def release = nil
    end.new(callable)
  end
  registry
end

def params(response_format: nil)
  values = { temperature: 0.0, max_tokens: 8 }
  values[:response_format] = response_format unless response_format.nil?
  Legion::Extensions::Llm::Canonical::Params.build(**values)
end

def schema
  { type: 'json_schema', json_schema: { name: 'fixture', schema: { type: 'object' }, strict: true } }
end

def vllm_provider
  Legion::Extensions::Llm::Vllm::Provider.new(
    vllm_api_base: 'http://fixture.invalid', vllm_api_key: nil
  )
end

def openai_provider
  Legion::Extensions::Llm::Openai::Provider.new(
    openai_api_base: 'http://fixture.invalid', openai_api_key: 'fixture-key'
  )
end

def run_openai_legacy
  provider = openai_provider
  transport = CapturedTransport.new({
                                      'id' => 'compat-openai-response',
                                      'choices' => [{ 'message' => { 'role' => 'assistant', 'content' => 'openai fixture' }, 'finish_reason' => 'stop' }],
                                      'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 2 }
                                    })
  provider.instance_variable_set(:@connection, transport)
  result = provider.complete([canonical_message], model: 'gpt-4o', params:, schema:)
  { result: result.to_h, payloads: transport.posts }
end

def run_openai_stream
  provider = openai_provider
  stream_body = [
    { id: 'compat-openai-stream', choices: [{ delta: { content: 'openai stream fixture' }, finish_reason: nil }] },
    { id: 'compat-openai-stream', choices: [{ delta: {}, finish_reason: 'stop' }] }
  ].map { |event| "data: #{Legion::JSON.generate(event)}\n\n" }.join
  stream_body << "data: [DONE]\n\n"
  transport = CapturedTransport.new({}, stream_body:)
  provider.instance_variable_set(:@connection, transport)
  chunks = []
  result = provider.complete([canonical_message], model: 'gpt-4o', params:, schema:) { |chunk| chunks << chunk }
  { result:, chunks:, payloads: transport.posts }
end

def run_vllm_legacy
  provider = vllm_provider
  transport = CapturedTransport.new({
                                      'id' => 'compat-response',
                                      'choices' => [{ 'message' => { 'role' => 'assistant', 'content' => 'fixture response' }, 'finish_reason' => 'stop' }],
                                      'usage' => { 'prompt_tokens' => 1, 'completion_tokens' => 2 }
                                    })
  provider.instance_variable_set(:@connection, transport)
  result = provider.complete([canonical_message], model: 'fixture-model', params: params, schema: schema)
  {
    result: result.to_h,
    payloads: transport.posts,
    precedence: transport.posts.last.dig(:payload, :response_format) ||
      transport.posts.last.dig(:payload, 'response_format')
  }
end

def run_vllm_stream
  provider = vllm_provider
  stream_body = [
    { id: 'compat-stream', choices: [{ delta: { content: 'stream fixture' }, finish_reason: nil }] },
    { id: 'compat-stream', choices: [{ delta: {}, finish_reason: 'stop' }] }
  ].map { |event| "data: #{Legion::JSON.generate(event)}\n\n" }.join
  stream_body << "data: [DONE]\n\n"
  transport = CapturedTransport.new({}, stream_body:)
  provider.instance_variable_set(:@connection, transport)
  chunks = []
  result = provider.complete([canonical_message], model: 'fixture-model', params: params, schema: schema) do |chunk|
    chunks << chunk
  end
  { result: result, chunks: chunks, payloads: transport.posts }
end

def run_anthropic_renderer
  provider = Legion::Extensions::Llm::Anthropic::Provider.new(
    anthropic_api_base: 'http://fixture.invalid', anthropic_api_key: 'fixture-key'
  )
  payload = provider.send(
    :render_payload, [canonical_message], tools: {}, model: 'claude-3', stream: false,
                                          schema:, thinking: nil, params:, tool_prefs: nil
  )
  { payload: payload }
end

def run_bedrock_renderer
  provider = Legion::Extensions::Llm::Bedrock::Provider.new(
    bedrock_region: 'us-east-1', bedrock_endpoint: 'http://fixture.invalid', bedrock_stub_responses: true
  )
  payload = provider.send(
    :converse_request, [canonical_message], model: 'fixture-model', params: params(response_format: schema),
                                            tools: {}, tool_prefs: nil, system: nil, thinking: nil
  )
  { payload: payload }
end

def executor_projection(response:, stream:)
  request = Legion::LLM::Inference::Request.build(
    id: "compat-#{stream ? 'stream' : 'sync'}", conversation_id: 'compat-conversation',
    messages: [canonical_message], stream:, routing: { provider: 'vllm', model: 'fixture-model' },
    test: true
  )
  executor_class = Class.new(Legion::LLM::Inference::Executor) do
    define_method(:execute_steps) do
      @raw_response = response
      @extracted_tokens = Struct.new(:input_tokens, :output_tokens).new(1, 1)
    end
  end
  result = executor_class.new(request).call
  {
    text: result.message.fetch(:content),
    stop: result.stop,
    non_success: result.stop[:reason].to_s != 'end_turn'
  }
end

def run_old_executor(response, stream_response:, stream_chunks:)
  {
    sync: executor_projection(response:, stream: false),
    stream: executor_projection(response: stream_response, stream: true),
    stream_chunks: stream_chunks.map(&:to_h)
  }
end

def run_projected_refusal(content:, refusal:, finish:, **)
  llm = Legion::Extensions::Llm
  provider_class = Class.new(llm::Provider) do
    include Legion::Extensions::Llm::Provider::OpenAICompatible

    def api_base = 'http://fixture.invalid'
    def response_format_capabilities(model:, **) = model == 'fixture-model' ? %i[json_mode structured_output] : []
  end
  provider_class.const_set(:EXECUTION_FEATURES, [llm::ProviderContract::RESPONSE_FORMAT_FEATURE].freeze)
  provider = provider_class.new(llm.config)
  body = {
    'id' => 'compat-refusal',
    'choices' => [{ 'message' => { 'content' => content, 'refusal' => refusal }.compact, 'finish_reason' => finish }]
  }
  events = [
    { id: 'compat-refusal-stream', choices: [{ delta: { content:, refusal: }.compact, finish_reason: nil }] },
    { id: 'compat-refusal-stream', choices: [{ delta: {}, finish_reason: finish }] }
  ]
  stream_body = events.map { |event| "data: #{Legion::JSON.generate(event)}\n\n" }.join
  stream_body << "data: [DONE]\n\n"
  provider.instance_variable_set(:@connection, CapturedTransport.new(body, stream_body:))

  response = provider.complete([canonical_message], model: 'fixture-model', params:, schema: {})
  chunks = []
  stream_response = provider.complete([canonical_message], model: 'fixture-model', params:, schema: {}) do |chunk|
    chunks << chunk
  end
  run_old_executor(response, stream_response:, stream_chunks: chunks)
end

def run_refusal_projection
  return nil if SHARED_PROFILE == 'baseline' || OPENAI_PROFILE

  {
    explicit: run_projected_refusal(content: '', refusal: 'declined', finish: 'stop'),
    empty: run_projected_refusal(content: '', refusal: '', finish: 'stop'),
    terminal: run_projected_refusal(content: 'declined', refusal: nil, finish: 'refusal'),
    limited: run_projected_refusal(content: '', refusal: 'declined', finish: 'length')
  }
end

def run_feature_admission
  return { supported: false, reason: 'baseline shared release has no typed feature' } if SHARED_PROFILE == 'baseline'

  format = Legion::Extensions::Llm::Canonical::ResponseFormat.build(type: :json_object)
  provider = OPENAI_PROFILE ? openai_provider : vllm_provider
  calls = 0
  provider.define_singleton_method(:connection) do
    calls += 1
    raise 'typed request reached released provider network boundary'
  end
  begin
    provider.complete([canonical_message], model: 'fixture-model', params:, response_format: format)
  rescue Legion::Extensions::Llm::Errors::UnsupportedExecutionFeature => e
    return { supported: true, outcome: e.class.name, provider_calls: calls }
  end
  raise 'released provider unexpectedly accepted typed response_format'
end

def run_old_responder_rejection
  return { supported: false, reason: 'new shared responder is not the old responder' } unless SHARED_PROFILE == 'baseline'

  payload = {
    request_id: 'old-v4-request', correlation_id: 'old-v4-correlation', idempotency_key: 'old-v4-idempotency',
    operation: 'chat', provider: 'vllm', provider_instance: 'fixture', model: 'fixture-model',
    params: { messages: [{ role: 'user', content: 'v4 fixture' }] }, reply_to: 'old-v4-reply',
    message_context: {}, caller: {}, trace_context: {}, signed_token: 'not-used', timeout_seconds: 10,
    expires_at: (Time.now.utc + 60).iso8601, protocol_version: 4,
    execution_contract: 'exact_offering_v1', offering_id: 'local:vllm:fixture:inference:fixture-model'
  }
  secret = 'lex55-fixture-secret-0123456789abcd'
  Legion::Settings[:crypt][:cluster_secret] = secret
  token = Legion::Crypt::JWT.issue(
    payload.merge(aud: 'lex-llm-fleet-worker', nbf: Time.now.to_i - 1),
    signing_key: secret, issuer: 'legion-llm', ttl: 60
  )
  calls = { count: 0 }
  registry = fixture_registry(payload, calls:)
  begin
    Legion::Extensions::Llm::Fleet::ProviderResponder.call(
      payload: payload.merge(signed_token: token), provider_family: 'vllm', registry:
    )
  rescue ArgumentError => e
    raise 'old ProviderResponder v4 rejection executed the callable' unless calls.fetch(:count).zero?

    reply = COMPAT_REPLY_CHANNEL.default_exchange.publishes.last
    return {
      supported: true,
      outcome: e.class.name,
      provider_calls: calls.fetch(:count),
      reply_publishes: COMPAT_REPLY_CHANNEL.default_exchange.publishes.size,
      message: e.message,
      reply_payload: reply && Legion::JSON.parse(reply.fetch(:payload))
    }
  end
  raise 'released old ProviderResponder admitted protocol v4'
end

def run_protocol
  protocol = Legion::Extensions::Llm::Fleet::Protocol
  payload = {
    request_id: 'v3-request', correlation_id: 'v3-correlation', idempotency_key: 'v3-idempotency',
    operation: 'chat', provider: 'vllm', provider_instance: 'fixture', model: 'fixture-model',
    params: { messages: [{ role: 'user', content: 'fleet fixture' }] }, reply_to: 'v3-reply',
    message_context: {}, caller: {}, trace_context: {},
    signed_token: 'not-used', timeout_seconds: 10, expires_at: (Time.now.utc + 60).iso8601,
    protocol_version: 3, execution_contract: 'exact_offering_v1',
    offering_id: 'local:vllm:fixture:inference:fixture-model'
  }
  envelope = Legion::Extensions::Llm::Fleet::ProviderResponder.parse_payload(payload)
  Legion::Extensions::Llm::Fleet::ProviderResponder.check_envelope!(envelope, provider_family: 'vllm')
  result = { default: protocol::VERSION, v3: { admitted: true, version: envelope.protocol_version } }
  if defined?(Legion::Crypt::JWT)
    Legion::Settings[:crypt][:cluster_secret] = 'lex55-fixture-secret-0123456789abcd'
    token = Legion::Crypt::JWT.issue(
      payload.merge(aud: 'lex-llm-fleet-worker', nbf: Time.now.to_i - 1),
      signing_key: 'lex55-fixture-secret-0123456789abcd', issuer: 'legion-llm', ttl: 60
    )
    claims = Legion::Extensions::Llm::Fleet::TokenValidator.validate!(
      token:, envelope: payload, record_replay: false
    )
    result[:v3][:signed] = { verified: true, protocol_version: claims[:protocol_version] }
    calls = { count: 0 }
    registry = fixture_registry(payload, calls:)
    response = Legion::Extensions::Llm::Fleet::ProviderResponder.call(
      payload: payload.merge(signed_token: token), provider_family: 'vllm', registry:
    )
    reply = COMPAT_REPLY_CHANNEL.default_exchange.publishes.last
    reply_payload = Legion::JSON.parse(reply.fetch(:payload))
    result[:v3][:execution] = {
      text: response.text,
      calls: calls.fetch(:count),
      reply_protocol_version: reply_payload.fetch(:protocol_version),
      reply_text: reply_payload.fetch(:response).fetch(:text)
    }
  end
  return result unless protocol.respond_to?(:serialize_arguments)

  result[:v4] = protocol.serialize_arguments(
    params: {
      messages: [{ role: 'user', content: 'hello' }],
      response_format: { type: 'json_object' },
      required_features: ['canonical_response_format.v1']
    }, version: 4, operation: :chat
  )
  result
end

result = {
  profile: PROFILE,
  versions: loaded_versions,
  legacy_payloads: [],
  providers: {},
  typed: run_feature_admission,
  old_executor: nil,
  refusal_projection: run_refusal_projection,
  old_responder: run_old_responder_rejection,
  protocol: run_protocol
}

if OPENAI_PROFILE
  legacy = run_openai_legacy
  stream = run_openai_stream
  result[:legacy_payloads] << legacy.fetch(:payloads)
  result[:legacy_payloads] << stream.fetch(:payloads)
  result[:providers][:openai] = legacy.merge(stream:)
  result[:old_executor] = run_old_executor(
    Legion::Extensions::Llm::Canonical::Response.from_hash(legacy.fetch(:result)),
    stream_response: stream.fetch(:result), stream_chunks: stream.fetch(:chunks)
  )
else
  legacy = run_vllm_legacy
  stream = run_vllm_stream
  result[:legacy_payloads] << legacy.fetch(:payloads)
  result[:legacy_payloads] << stream.fetch(:payloads)
  result[:providers][:vllm] = legacy.merge(stream:)
  result[:providers][:anthropic] = run_anthropic_renderer
  result[:providers][:bedrock] = run_bedrock_renderer
  result[:legacy_payloads] << result[:providers].fetch(:anthropic).fetch(:payload)
  result[:legacy_payloads] << result[:providers].fetch(:bedrock).fetch(:payload)
  result[:old_executor] = run_old_executor(
    Legion::Extensions::Llm::Canonical::Response.build(text: 'declined', stop_reason: :error, model: 'fixture-model'),
    stream_response: stream.fetch(:result),
    stream_chunks: stream.fetch(:chunks)
  )
end

File.write(File.join(OUTPUT, "#{PROFILE}.payloads.json"), Legion::JSON.pretty_generate(result))
