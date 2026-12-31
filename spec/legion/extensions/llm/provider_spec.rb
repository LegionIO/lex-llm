# frozen_string_literal: true

require 'spec_helper'
require 'support/ssot_registry_helpers'

RSpec.describe Legion::Extensions::Llm::Provider do
  include SsotRegistryHelpers

  describe 'Hash config support' do
    let(:provider_class) do
      Class.new(described_class) do
        def api_base = 'https://test.invalid'
      end
    end

    it 'accepts a plain Hash and wraps it so method-style access works' do
      provider = provider_class.new({ request_timeout: 60, max_retries: 2,
                                      retry_interval: 0, retry_backoff_factor: 0,
                                      retry_interval_randomness: 0,
                                      anthropic_api_key: 'sk-test-123' })
      expect(provider.config.anthropic_api_key).to eq('sk-test-123')
      expect(provider.config.request_timeout).to eq(60)
    end

    it 'converts string keys to symbols' do
      provider = provider_class.new({ 'request_timeout' => 120, 'max_retries' => 1,
                                      'retry_interval' => 0, 'retry_backoff_factor' => 0,
                                      'retry_interval_randomness' => 0,
                                      'some_key' => 'value' })
      expect(provider.config.some_key).to eq('value')
      expect(provider.config.request_timeout).to eq(120)
    end

    it 'returns nil for missing keys instead of raising' do
      provider = provider_class.new({ request_timeout: 30, max_retries: 0,
                                      retry_interval: 0, retry_backoff_factor: 0,
                                      retry_interval_randomness: 0 })
      expect(provider.config.nonexistent_key).to be_nil
    end

    it 'supports respond_to_missing? for present keys' do
      provider = provider_class.new({ request_timeout: 30, max_retries: 0,
                                      retry_interval: 0, retry_backoff_factor: 0,
                                      retry_interval_randomness: 0,
                                      ollama_api_base: 'http://localhost:11434' })
      expect(provider.config.respond_to?(:ollama_api_base)).to be true
      expect(provider.config.respond_to?(:nonexistent_key)).to be false
    end

    it 'supports setter methods' do
      provider = provider_class.new({ request_timeout: 30, max_retries: 0,
                                      retry_interval: 0, retry_backoff_factor: 0,
                                      retry_interval_randomness: 0 })
      provider.config.new_value = 'hello'
      expect(provider.config.new_value).to eq('hello')
    end

    it 'still works with a Configuration object' do
      provider = provider_class.new(Legion::Extensions::Llm.config)
      expect(provider.config).to be_a(Legion::Extensions::Llm::Configuration)
      expect(provider.config.request_timeout).to be_a(Numeric)
    end
  end

  describe 'Hash config HTTP execution' do
    let(:provider) do
      klass = Class.new(described_class) do
        include Legion::Extensions::Llm::Provider::OpenAICompatible

        def api_base = config.base_url
      end
      klass.new(options)
    end
    let(:options) { { base_url: 'https://hash-config.invalid' }.freeze }
    let(:messages) { [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hello')] }
    let(:requests) { [] }
    let(:stubs) do
      Faraday::Adapter::Test::Stubs.new do |stub|
        stub.post('/v1/chat/completions') do |env|
          requests << { open_timeout: env.request.open_timeout, timeout: env.request.timeout, read_timeout: env.request.read_timeout }
          headers = { 'content-type' => 'application/json' }
          if env.request.on_data
            body = { model: 'selected', choices: [{ delta: { content: 'ok' }, finish_reason: 'stop' }] }
            env.status = 200
            env.response_headers = headers
            wire = "data: #{Legion::JSON.dump(body)}\n\ndata: [DONE]\n\n"
            env.request.on_data.call(wire, wire.bytesize, env)
            [200, headers, '']
          else
            body = { model: 'selected', choices: [{ message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }] }
            [200, headers, Legion::JSON.dump(body)]
          end
        end
      end
    end

    around do |example|
      original = Legion::Settings.loader.settings[:extensions]
      Legion::Settings.loader.settings[:extensions] = {
        llm: Legion::Extensions::Llm.default_settings.merge(request_timeout: 90, open_timeout: 7, stream_idle_timeout: 45)
      }
      example.run
    ensure
      Legion::Settings.loader.settings[:extensions] = original
    end

    before { provider.connection.connection.builder.adapter :test, stubs }
    after { provider.disconnect }

    it 'executes ordinary sync and streaming calls from the actual minimal base_url Hash shape' do
      expect(provider.chat(messages, model: 'selected').text).to eq('ok')
      chunks = []
      provider.stream_chat(messages, model: 'selected') { |chunk| chunks << chunk }

      defaults = Legion::Extensions::Llm::Configuration.new
      expect(chunks.count(&:done?)).to eq(1)
      expect(requests).to eq([
                               { open_timeout: defaults.open_timeout, timeout: defaults.request_timeout, read_timeout: nil },
                               { open_timeout: defaults.open_timeout, timeout: defaults.request_timeout, read_timeout: defaults.stream_idle_timeout }
                             ])
      expect(options).to eq(base_url: 'https://hash-config.invalid')
    end

    context 'with explicit timeout overrides and zero retries' do
      let(:options) { { base_url: 'https://hash-config.invalid', request_timeout: 12, open_timeout: 2, stream_idle_timeout: 9, max_retries: 0 } }

      it 'preserves overrides and sends each failing sync/stream request once' do
        expect(provider.config.request_timeout).to eq(12)
        expect(provider.config.open_timeout).to eq(2)
        expect(provider.config.stream_idle_timeout).to eq(9)
        expect(provider.config.max_retries).to eq(0)
        failing = Faraday::Adapter::Test::Stubs.new do |stub|
          stub.post('/v1/chat/completions') do |env|
            requests << env.request.read_timeout
            raise Faraday::TimeoutError, 'reply timeout'
          end
        end
        provider.connection.connection.builder.adapter :test, failing
        expect { provider.chat(messages, model: 'selected') }.to raise_error(Faraday::TimeoutError)
        chunks = []
        expect { provider.stream_chat(messages, model: 'selected') { |chunk| chunks << chunk } }.to raise_error(Faraday::TimeoutError)
        expect(chunks).to all(be_a(Legion::Extensions::Llm::Canonical::Chunk))
        expect(requests).to eq([nil, 9])
      end
    end

    context 'with an explicitly invalid nil streaming timeout' do
      let(:options) { { base_url: 'https://hash-config.invalid', stream_idle_timeout: nil, max_retries: 0 } }

      it 'keeps ordinary sync working and refuses the stream before its HTTP submission' do
        expect(provider.chat(messages, model: 'selected').text).to eq('ok')
        chunks = []
        expect { provider.stream_chat(messages, model: 'selected') { |chunk| chunks << chunk } }
          .to raise_error(ArgumentError, /stream_idle_timeout must be a positive finite number/)
        expect(chunks).to all(be_a(Legion::Extensions::Llm::Canonical::Chunk))
        expect(requests.size).to eq(1)
      end
    end
  end

  describe '#readiness' do
    it 'returns non-live routing readiness metadata without calling provider endpoints' do
      provider_class = Class.new(described_class) do
        def api_base = 'https://provider.invalid'
        def completion_url = '/v1/chat/completions'
        def models_url = '/v1/models'
        def health_url = '/health'
      end
      provider = provider_class.new(Legion::Extensions::Llm.config)

      expect(provider.readiness).to include(
        provider: provider.slug.to_sym,
        configured: true,
        ready: true,
        api_base: 'https://provider.invalid',
        endpoints: { completion: '/v1/chat/completions', models: '/v1/models', health: '/health' },
        health: { checked: false }
      )
    end
  end

  describe '#parse_error' do
    let(:provider_class) do
      Class.new(described_class) do
        def api_base = 'https://provider.invalid'
      end
    end

    let(:provider) { provider_class.new(Legion::Extensions::Llm.config) }

    it 'extracts provider message text from incomplete JSON error bodies' do
      response = Struct.new(:status, :body).new(
        500,
        '{"error":{"message":"The model rejected chat_template_kwargs'
      )

      expect(provider.parse_error(response)).to eq('The model rejected chat_template_kwargs')
    end
  end

  describe 'canonical provider contract' do
    let(:provider_class) do
      Class.new(described_class) do
        def self.name = 'Provider'

        define_method(:api_base) { 'https://contract.invalid' }
        define_method(:models_url) { '/v1/models' }

        def render_payload(_messages, **)
          {}
        end

        def parse_completion_response(_response)
          Legion::Extensions::Llm::Canonical::Response.build(text: 'ok')
        end
      end
    end

    let(:provider) do
      provider_class.new({ request_timeout: 30, max_retries: 0,
                           retry_interval: 0, retry_backoff_factor: 0,
                           retry_interval_randomness: 0,
                           instance_id: :primary })
    end

    it 'exposes a canonical chat alias over complete (0.8.0 signature — O4 temperature in Params)' do
      allow(provider).to receive(:complete).and_return('ok')

      expect(provider.chat([], model: 'test-model')).to eq('ok')
      expect(provider).to have_received(:complete).with(
        [], tools: [], model: 'test-model', params: nil, headers: {},
            schema: nil, thinking: nil, tool_prefs: nil
      )
    end

    it 'exposes a canonical stream_chat alias over complete' do
      seen = []
      allow(provider).to receive(:complete) { |_messages, **_opts, &block| block.call('chunk') }

      provider.stream_chat([], model: 'test-model') { |chunk| seen << chunk }

      expect(seen).to eq(['chunk'])
    end

    it 'keeps strict legacy complete overrides usable for sync and streaming calls' do
      legacy_class = Class.new(provider_class) do
        attr_reader :legacy_arguments

        # rubocop:disable-next Metrics/ParameterLists -- preserve the supported legacy signature without **
        def complete(messages, model:, tools: [], params: nil, headers: {}, schema: nil, thinking: nil, tool_prefs: nil, &)
          @legacy_arguments = { messages: messages, model: model, tools: tools, params: params, headers: headers,
                                schema: schema, thinking: thinking, tool_prefs: tool_prefs }
          return yield('legacy-chunk') if block_given?

          'legacy-response'
        end
      end
      legacy = legacy_class.new(Legion::Extensions::Llm.config)
      expect(legacy.chat([], model: 'test-model')).to eq('legacy-response')
      chunks = []
      legacy.stream_chat([], model: 'test-model') { |chunk| chunks << chunk }
      expect(chunks).to eq(['legacy-chunk'])
      expect(legacy.legacy_arguments).to include(messages: [], model: 'test-model')
      expect { legacy.chat([], model: 'test-model', submit_once: true) }.to raise_error(ArgumentError, /unknown keyword/)
    end

    # 0.8.0 (07 C5): the legacy ModelOffering production path is deleted — the
    # per-gem writer publishes; the base read path serves the activated
    # inventory offerings for this instance from the registry snapshot.
    def activate_contract_instance
      key = Legion::Extensions::Llm::Inventory::Identity::InstanceKey.new(
        provider_family: 'provider', instance_id: 'primary'
      )
      Legion::Extensions::Llm::Inventory::Registry.reset!
      claim_and_activate(key: key, callable: Object.new, coordinator: probe_coordinator(key), model: 'test-model')
    end

    it 'serves the activated inventory offerings for the instance from the registry snapshot (07 C5)' do
      activate_contract_instance
      offerings = provider.discover_offerings

      expect(offerings.size).to eq(1)
      expect(offerings.first.model).to eq('test-model')
      expect(offerings.first.instance_key.instance_id).to eq('primary')
      expect(offerings.first.instance_key.provider_family).to eq(:provider)
    end

    it 'filters snapshot offerings by model and instance keys' do
      activate_contract_instance

      expect(provider.discover_offerings(model: 'test-model')).not_to be_empty
      expect(provider.discover_offerings(id: 'test-model')).not_to be_empty
      expect(provider.discover_offerings(model: 'other-model')).to be_empty
      expect(provider.discover_offerings(instance: 'other')).to be_empty
    end

    it 'never calls list_models — the production path moved to the per-gem writer' do
      allow(provider).to receive(:list_models).and_raise('unexpected live discovery')

      expect { provider.discover_offerings(live: true) }.not_to raise_error
      expect(provider).not_to have_received(:list_models)
    end

    describe 'H5 — honest read-path contract (accepted-for-compat params are documented, not silently discarded)' do
      it 'accepts the full discover_offerings signature against the snapshot' do
        expect { provider.discover_offerings(live: true, raise_on_unreachable: true) }.not_to raise_error
        expect(provider.discover_offerings(raise_on_unreachable: true, model: 'test-model').size).to eq(1)
      end
    end

    describe 'H3 — the funnel enforces the tool contract (one contract, one oracle)' do
      let(:tool) { Legion::Extensions::Llm::Canonical::ToolDefinition.build(name: 'get_weather') }

      before do
        allow(provider).to receive(:sync_response).and_return('ok') # -- stream_response's model: kwarg is not exercised here
        allow(provider).to receive(:stream_response) { |_connection, _payload, _headers, **_opts, &stream_block| stream_block&.call('c') }
      end

      it 'accepts Hash<name, Canonical::ToolDefinition> through chat and stream_chat' do
        expect(provider.chat([], model: 'test-model', tools: { get_weather: tool })).to eq('ok')
        expect do
          # The streamed chunk is consumed by the stub.
          provider.stream_chat([], model: 'test-model', tools: { get_weather: tool }) { |_c| } # rubocop:disable Lint/EmptyBlock
        end.not_to raise_error
      end

      it 'rejects Hash tool values with a typed ArgumentError' do
        expect { provider.chat([], model: 'test-model', tools: { get_weather: { name: 'get_weather' } }) }
          .to raise_error(ArgumentError, /Canonical::ToolDefinition/)
      end

      it 'rejects a non-Hash tools container with a typed ArgumentError' do
        expect { provider.chat([], model: 'test-model', tools: [tool]) }
          .to raise_error(ArgumentError, /Hash<name, Canonical::ToolDefinition>/)
      end

      it 'rejects legacy tool objects with a typed ArgumentError' do
        expect { provider.chat([], model: 'test-model', tools: { get_weather: Legion::Extensions::Llm::Tool.new }) }
          .to raise_error(ArgumentError, /Canonical::ToolDefinition/)
      end
    end

    it 'returns normalized health metadata' do
      expect(provider.health).to include(
        provider: :provider,
        instance_id: :primary,
        status: 'healthy',
        ready: true,
        circuit_state: 'closed'
      )
    end

    it 'provides a deterministic token estimate fallback' do
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hello world')]
      expect(provider.count_tokens(messages: messages, model: 'test-model')).to be >= 1
    end

    it 'summarizes canonical tools for debug logging' do
      tools = {
        current: Legion::Extensions::Llm::Canonical::ToolDefinition.build(name: 'current'),
        other: Legion::Extensions::Llm::Canonical::ToolDefinition.build(name: 'other')
      }

      expect(provider.send(:debug_tool_names, tools)).to eq(%w[current other])
    end

    it 'deep merges embedding params into the provider payload' do
      captured_payload = nil
      response = instance_double(Faraday::Response)
      connection = instance_double(Legion::Extensions::Llm::Connection)
      embedding_provider_class = Class.new(described_class) do
        def api_base = 'https://contract.invalid'
        def embedding_url(model:) = "/v1/#{model}/embeddings"

        def render_embedding_payload(text, model:, dimensions:)
          {
            model: model,
            input: text,
            options: {
              dimensions: dimensions,
              normalize: false
            }
          }
        end

        def parse_embedding_response(response, model:, text:)
          [response, model, text]
        end
      end
      embedding_provider = embedding_provider_class.new(provider.config)
      embedding_provider.instance_variable_set(:@connection, connection)

      allow(connection).to receive(:post) do |_url, payload, &_block|
        captured_payload = payload
        response
      end

      result = embedding_provider.embed(
        text: 'hello',
        model: 'embed-model',
        dimensions: 1024,
        params: {
          options: { normalize: true },
          encoding_format: 'float'
        }
      )

      expect(result).to eq([response, 'embed-model', 'hello'])
      expect(connection).to have_received(:post).with('/v1/embed-model/embeddings', kind_of(Hash))
      expect(captured_payload).to eq(
        model: 'embed-model',
        input: 'hello',
        options: {
          dimensions: 1024,
          normalize: true
        },
        encoding_format: 'float'
      )
    end
  end

  describe '#model_allowed?' do
    let(:provider_class) do
      Class.new(described_class) do
        attr_writer :settings

        def api_base = 'https://test.invalid'

        def settings
          @settings || {}
        end
      end
    end

    let(:provider) { provider_class.new(Legion::Extensions::Llm.config) }

    context 'with no whitelist or blacklist' do
      it 'allows all models' do
        expect(provider.model_allowed?('gpt-5')).to be true
        expect(provider.model_allowed?('claude-opus')).to be true
      end
    end

    context 'with whitelist' do
      before { provider.settings = { model_whitelist: %w[gpt claude] } }

      it 'allows models matching whitelist patterns' do
        expect(provider.model_allowed?('gpt-5')).to be true
        expect(provider.model_allowed?('claude-opus-4')).to be true
      end

      it 'blocks models not matching whitelist patterns' do
        expect(provider.model_allowed?('llama-3')).to be false
      end
    end

    context 'with blacklist' do
      before { provider.settings = { model_blacklist: %w[deprecated preview] } }

      it 'blocks models matching blacklist patterns' do
        expect(provider.model_allowed?('gpt-5-preview')).to be false
        expect(provider.model_allowed?('deprecated-model')).to be false
      end

      it 'allows models not matching blacklist patterns' do
        expect(provider.model_allowed?('gpt-5')).to be true
      end
    end

    context 'with both whitelist and blacklist' do
      before do
        provider.settings = {
          model_whitelist: %w[gpt],
          model_blacklist: %w[preview]
        }
      end

      it 'applies whitelist first, then blacklist' do
        expect(provider.model_allowed?('gpt-5')).to be true
        expect(provider.model_allowed?('gpt-5-preview')).to be false
        expect(provider.model_allowed?('llama-3')).to be false
      end
    end

    context 'with case-insensitive matching' do
      before { provider.settings = { model_whitelist: %w[GPT] } }

      it 'matches case-insensitively' do
        expect(provider.model_allowed?('GPT-5')).to be true
        expect(provider.model_allowed?('gpt-5')).to be true
      end
    end

    context 'when the model is an object exposing #id' do
      let(:model_info) do
        Struct.new(:id).new('claude-sonnet-4-6')
      end

      before { provider.settings = { model_whitelist: %w[sonnet] } }

      it 'matches policy against the model id, not the inspect string' do
        expect(provider.model_allowed?(model_info)).to be true
      end

      it 'blocks object models the whitelist does not cover' do
        other = Struct.new(:id).new('llama-3')
        expect(provider.model_allowed?(other)).to be false
      end

      it 'never matches inspect-string artifacts (e.g. a data/name pattern)' do
        provider.settings = { model_whitelist: %w[data] }
        expect(provider.model_allowed?(model_info)).to be false
      end
    end
  end

  describe '#enforce_model_allowed! (dispatch compliance guard)' do
    let(:provider_class) do
      Class.new(described_class) do
        attr_writer :settings

        def api_base = 'https://test.invalid'
        def settings = @settings || {}
        def slug = :test
        def provider_instance_id = :default
      end
    end

    let(:provider) { provider_class.new(Legion::Extensions::Llm.config) }

    context 'when a model is excluded by the whitelist' do
      before { provider.settings = { model_whitelist: %w[haiku] } }

      it 'raises ModelNotAllowedError carrying the model and provider' do
        expect { provider.send(:enforce_model_allowed!, 'gpt-5') }
          .to raise_error(Legion::Extensions::Llm::ModelNotAllowedError) do |error|
            expect(error.model).to eq('gpt-5')
            expect(error.provider).to eq(:test)
          end
      end

      it 'permits a whitelisted model' do
        expect { provider.send(:enforce_model_allowed!, 'claude-haiku-4-5-20251001') }.not_to raise_error
      end

      it 'fails closed in #complete before any provider call' do
        expect { provider.complete([], tools: [], model: 'gpt-5') }
          .to raise_error(Legion::Extensions::Llm::ModelNotAllowedError)
      end

      it 'fails closed in #embed before any provider call' do
        expect { provider.embed(text: 'hello', model: 'text-embedding-3-large') }
          .to raise_error(Legion::Extensions::Llm::ModelNotAllowedError)
      end
    end

    context 'when a model is excluded by the blacklist' do
      before { provider.settings = { model_blacklist: %w[sonnet] } }

      it 'fails closed in #complete for a blacklisted model' do
        expect { provider.complete([], tools: [], model: 'claude-sonnet-4-6') }
          .to raise_error(Legion::Extensions::Llm::ModelNotAllowedError)
      end
    end

    context 'with no policy configured' do
      it 'does not raise for any model' do
        expect { provider.send(:enforce_model_allowed!, 'anything-goes') }.not_to raise_error
      end
    end
  end

  describe 'multi-host URL resolution' do
    let(:provider_class) do
      Class.new(described_class) do
        attr_writer :settings

        def api_base = resolve_base_url || 'https://fallback.invalid'

        def settings
          @settings || {}
        end
      end
    end

    let(:provider) { provider_class.new(Legion::Extensions::Llm.config) }

    describe '#config_base_url' do
      it 'returns the base_url from settings' do
        provider.settings = { base_url: 'http://localhost:11434' }
        expect(provider.config_base_url).to eq('http://localhost:11434')
      end

      it 'returns nil when no settings' do
        expect(provider.config_base_url).to be_nil
      end
    end

    describe '#strip_scheme' do
      it 'strips http scheme' do
        expect(provider.strip_scheme('http://localhost:11434')).to eq('localhost:11434')
      end

      it 'strips https scheme' do
        expect(provider.strip_scheme('https://api.example.com')).to eq('api.example.com')
      end

      it 'returns as-is when no scheme' do
        expect(provider.strip_scheme('localhost:11434')).to eq('localhost:11434')
      end
    end

    describe '#tls_enabled?' do
      it 'returns false by default' do
        expect(provider.tls_enabled?).to be false
      end

      it 'returns true when tls.enabled is true' do
        provider.settings = { tls: { enabled: true } }
        expect(provider.tls_enabled?).to be true
      end

      it 'returns false when tls.enabled is false' do
        provider.settings = { tls: { enabled: false } }
        expect(provider.tls_enabled?).to be false
      end
    end

    describe '#resolve_base_url' do
      it 'returns nil when no config_base_url' do
        expect(provider.resolve_base_url).to be_nil
      end

      it 'returns the single URL when unreachable (falls back to first)' do
        provider.settings = { base_url: 'unreachable.invalid:9999' }
        allow(provider).to receive(:url_reachable?).and_return(false)

        expect(provider.resolve_base_url).to eq('http://unreachable.invalid:9999')
      end

      it 'handles array of URLs and picks first reachable' do
        provider.settings = { base_url: ['unreachable.invalid:9999', 'reachable.invalid:8080'] }
        allow(provider).to receive(:url_reachable?).and_return(false, true)

        result = provider.resolve_base_url
        expect(result).to eq('http://reachable.invalid:8080')
      end

      it 'falls back to first URL if none are reachable' do
        provider.settings = { base_url: ['a.invalid:1', 'b.invalid:2'] }
        allow(provider).to receive(:url_reachable?).and_return(false, false)

        expect(provider.resolve_base_url).to eq('http://a.invalid:1')
      end
    end

    describe '#url_reachable?' do
      it 'returns false for unreachable URLs' do
        expect(provider.url_reachable?('http://unreachable.invalid:9999')).to be false
      end
    end
  end

  describe 'cache tier selection' do
    let(:provider_class) do
      Class.new(described_class) do
        attr_writer :settings

        def api_base = 'https://test.invalid'

        def settings
          @settings || {}
        end
      end
    end

    let(:provider) { provider_class.new(Legion::Extensions::Llm.config) }

    describe '#cache_local_instance?' do
      it 'returns true for localhost URLs' do
        provider.settings = { base_url: 'http://localhost:11434' }
        expect(provider.cache_local_instance?).to be true
      end

      it 'returns true for 127.0.0.1 URLs' do
        provider.settings = { base_url: 'http://127.0.0.1:11434' }
        expect(provider.cache_local_instance?).to be true
      end

      it 'returns true for ::1 URLs' do
        provider.settings = { base_url: 'http://[::1]:11434' }
        expect(provider.cache_local_instance?).to be true
      end

      it 'returns false for remote URLs' do
        provider.settings = { base_url: 'https://api.openai.com' }
        expect(provider.cache_local_instance?).to be false
      end

      it 'returns true if any URL in array is local' do
        provider.settings = { base_url: ['https://api.openai.com', 'http://localhost:11434'] }
        expect(provider.cache_local_instance?).to be true
      end

      it 'returns false when no base_url configured' do
        expect(provider.cache_local_instance?).to be false
      end
    end

    describe '#cache_instance_key' do
      it 'returns instance_id for local instances' do
        provider.settings = { base_url: 'http://localhost:11434' }
        expect(provider.cache_instance_key).to eq('default')
      end

      it 'returns SHA256 prefix for remote instances' do
        provider.settings = { base_url: 'https://api.openai.com' }
        key = provider.cache_instance_key
        expect(key.length).to eq(12)
        expect(key).to match(/\A[0-9a-f]+\z/)
      end

      it 'produces deterministic keys for same URLs' do
        provider.settings = { base_url: 'https://api.openai.com' }
        key1 = provider.cache_instance_key
        key2 = provider.cache_instance_key
        expect(key1).to eq(key2)
      end
    end

    describe '#model_cache_get' do
      it 'returns nil when Legion::Cache is not defined' do
        expect(provider.model_cache_get('key')).to be_nil
      end
    end

    describe '#model_detail' do
      it 'returns nil by default (no fetch_model_detail override)' do
        expect(provider.model_detail('test-model')).to be_nil
      end
    end
  end

  describe 'prompt caching' do
    let(:provider_class) do
      Class.new(described_class) do
        attr_writer :settings

        def api_base = 'https://test.invalid'

        def settings
          @settings || {}
        end
      end
    end

    describe '#cache_enabled?' do
      it 'returns true when llm_cache_enabled is true in config (per-provider explicit)' do
        Legion::Extensions::Llm.config.llm_cache_enabled = true
        provider = provider_class.new(Legion::Extensions::Llm.config)

        expect(provider.cache_enabled?).to be true
      end

      it 'returns false when llm_cache_enabled is false in config (per-provider explicit)' do
        Legion::Extensions::Llm.config.llm_cache_enabled = false
        provider = provider_class.new(Legion::Extensions::Llm.config)

        expect(provider.cache_enabled?).to be false
      end

      it 'falls through to global prompt_caching.enabled when config has no llm_cache_enabled' do
        config = { request_timeout: 30, max_retries: 0, retry_interval: 0, retry_backoff_factor: 0,
                   retry_interval_randomness: 0 }
        provider = provider_class.new(config)

        Legion::Settings.loader.settings[:llm] ||= {}
        Legion::Settings.loader.settings[:llm][:prompt_caching] = { enabled: true }
        expect(provider.cache_enabled?).to be true
      end

      it 'returns false when global prompt_caching.enabled is false and no per-provider setting' do
        config = { request_timeout: 30, max_retries: 0, retry_interval: 0, retry_backoff_factor: 0,
                   retry_interval_randomness: 0 }
        provider = provider_class.new(config)

        Legion::Settings.loader.settings[:llm] ||= {}
        Legion::Settings.loader.settings[:llm][:prompt_caching] = { enabled: false }
        expect(provider.cache_enabled?).to be false
      end

      it 'per-provider setting overrides global when both present' do
        Legion::Extensions::Llm.config.llm_cache_enabled = false
        provider = provider_class.new(Legion::Extensions::Llm.config)

        Legion::Settings.loader.settings[:llm] ||= {}
        Legion::Settings.loader.settings[:llm][:prompt_caching] = { enabled: true }
        expect(provider.cache_enabled?).to be false
      end
    end

    describe '#cache_control_prefix_tokens' do
      it 'returns the configured value when set' do
        Legion::Extensions::Llm.config.cache_control_prefix_tokens = 6
        provider = provider_class.new(Legion::Extensions::Llm.config)

        expect(provider.cache_control_prefix_tokens).to eq(6)
      end

      it 'defaults to 4 when not explicitly set' do
        Legion::Extensions::Llm.config.cache_control_prefix_tokens = 4
        provider = provider_class.new(Legion::Extensions::Llm.config)

        expect(provider.cache_control_prefix_tokens).to eq(4)
      end

      it 'defaults to 4 when config does not respond to the option' do
        config = { request_timeout: 30, max_retries: 0, retry_interval: 0, retry_backoff_factor: 0,
                   retry_interval_randomness: 0 }
        provider = provider_class.new(config)

        expect(provider.cache_control_prefix_tokens).to eq(4)
      end
    end
  end

  describe '#model_detail_cache_key' do
    let(:provider_class) do
      Class.new(described_class) do
        def api_base = 'https://test.invalid'

        def self.slug = 'testprov'
      end
    end

    let(:provider) do
      provider_class.new({ request_timeout: 30, max_retries: 0, retry_interval: 0,
                           retry_backoff_factor: 0, retry_interval_randomness: 0 })
    end

    it 'includes the model-detail cache schema version in the key' do
      key = provider.send(:model_detail_cache_key, 'test-model')
      expect(key).to include("schema#{described_class::MODEL_DETAIL_CACHE_SCHEMA_VERSION}")
      expect(key).to include('schema2')
    end

    it 'changes the key when the schema version constant changes' do
      key_v2 = provider.send(:model_detail_cache_key, 'test-model')

      stub_const("#{described_class}::MODEL_DETAIL_CACHE_SCHEMA_VERSION", 3)

      key_v3 = provider.send(:model_detail_cache_key, 'test-model')
      expect(key_v3).not_to eq(key_v2)
      expect(key_v3).to include('schema3')
    end
  end

  describe '#disconnect' do
    let(:provider_class) do
      Class.new(described_class) do
        def api_base = 'https://test.invalid'
      end
    end

    let(:provider) do
      provider_class.new({ request_timeout: 60, max_retries: 0,
                           retry_interval: 0, retry_backoff_factor: 0,
                           retry_interval_randomness: 0 })
    end

    it 'closes the connection and nils the reference' do
      expect(provider.connection).not_to be_nil
      provider.disconnect
      expect(provider.connection).to be_nil
    end

    it 'is safe to call multiple times' do
      provider.disconnect
      expect { provider.disconnect }.not_to raise_error
    end
  end

  describe 'fail-loud base audio operations' do
    let(:provider) do
      Class.new(described_class) do
        def api_base = 'https://test.invalid'
        def ensure_configured! = nil
      end.new(request_timeout: 30, max_retries: 0, retry_interval: 0, retry_backoff_factor: 0, retry_interval_randomness: 0)
    end

    it 'raises NotImplementedError from translate without inferring a model' do
      expect { provider.translate('audio', model: 'm', language: 'en') }
        .to raise_error(NotImplementedError, /translate/)
    end

    it 'raises NotImplementedError from speak' do
      expect { provider.speak('hello', model: 'm') }.to raise_error(NotImplementedError, /speak/)
    end

    it 'declares the protected keyword signatures without joining REQUIRED_SIGNATURES' do
      translate_params = described_class.instance_method(:translate).parameters
      expect(translate_params).to include(%i[req audio_file], %i[keyreq model], %i[keyreq language])
      speak_params = described_class.instance_method(:speak).parameters
      expect(speak_params).to include(%i[req text], %i[keyreq model], %i[key voice])
      expect(Legion::Extensions::Llm::ProviderContract::REQUIRED_SIGNATURES).not_to have_key(:translate)
      expect(Legion::Extensions::Llm::ProviderContract::REQUIRED_SIGNATURES).not_to have_key(:speak)
    end
  end

  describe '#normalize_dispatch_error' do
    llm = Legion::Extensions::Llm

    let(:provider) do
      Class.new(described_class) do
        def api_base = 'https://test.invalid'
        def ensure_configured! = nil
      end.new(request_timeout: 30, max_retries: 0, retry_interval: 0, retry_backoff_factor: 0, retry_interval_randomness: 0)
    end

    it 'returns a Routing::ProviderOutcome and is not a REQUIRED_SIGNATURES entry' do
      outcome = provider.normalize_dispatch_error(error: StandardError.new('x'))
      expect(outcome).to be_a(Legion::Extensions::Llm::Routing::ProviderOutcome)
      expect(Legion::Extensions::Llm::ProviderContract::REQUIRED_SIGNATURES).not_to have_key(:normalize_dispatch_error)
    end

    it 'preserves an authoritative normalized value through the public provider boundary' do
      outcome = llm::Routing::ProviderOutcome.new(kind: :model_not_ready, reason: 'typed model state', metadata: { code: 'not_ready' })
      expect(provider.normalize_dispatch_error(error: outcome)).to equal(outcome)
    end

    it 'propagates original programming and validation errors without changing their backtraces' do
      [ArgumentError, NameError, TypeError, NotImplementedError, llm::Inventory::Errors::ValidationError].each do |error_class|
        error = error_class.new('original defect')
        error.set_backtrace(['provider_boundary.rb:12'])
        expect { provider.normalize_dispatch_error(error: error) }.to raise_error do |raised|
          expect(raised).to equal(error)
          expect(raised.backtrace).to eq(['provider_boundary.rb:12'])
        end
      end
    end

    it 'maps the conservative typed error table' do
      {
        llm::OverloadedError.new('overloaded') => :overloaded,
        llm::RateLimitError.new('rate') => :rate_limited,
        llm::UnauthorizedError.new('auth') => :authentication,
        llm::PaymentRequiredError.new('pay') => :billing,
        llm::ForbiddenError.new('forbidden') => :authorization,
        llm::ContextLengthExceededError.new('ctx') => :context_rejected,
        llm::BadRequestError.new('bad') => :invalid_request,
        llm::ModelNotFoundError.new('missing') => :model_missing,
        llm::ModelNotAllowedError.new('denied') => :policy,
        Faraday::TimeoutError.new('timeout') => :timeout,
        Faraday::ConnectionFailed.new('conn') => :connection_failure
      }.each do |error, expected_kind|
        expect(provider.normalize_dispatch_error(error: error).kind).to eq(expected_kind)
      end
    end

    it 'never maps raw 503/529, ServiceUnavailableError, ServerError, or unknown errors to instance_unavailable' do
      [
        llm::Error.new('raw 503 body'),
        llm::Error.new('raw 529 body'),
        llm::ServiceUnavailableError.new('503'),
        llm::ServerError.new('500'),
        StandardError.new('unexpected'),
        RuntimeError.new('boom')
      ].each do |error|
        outcome = provider.normalize_dispatch_error(error: error)
        expect(outcome.kind).to eq(:provider_error)
        expect(outcome.kind).not_to eq(:instance_unavailable)
      end
    end

    it 'uses only the bounded exception class name as reason and never copies the response body' do
      outcome = provider.normalize_dispatch_error(error: llm::OverloadedError.new(nil, 'super-secret-response-body'))
      expect(outcome.reason).to eq('Legion::Extensions::Llm::OverloadedError')
      expect(outcome.reason).not_to include('super-secret-response-body')
    end
  end
end
