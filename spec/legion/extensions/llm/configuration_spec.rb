# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Configuration do
  describe 'DSL defaults' do
    subject(:config) { described_class.new }

    it 'applies core default values' do
      expect(config.request_timeout).to eq(300)
      expect(config.open_timeout).to eq(5)
      expect(config.stream_idle_timeout).to eq(300)
      expect(config.max_retries).to eq(3)
      expect(config.retry_interval).to eq(0.1)
      expect(config.retry_backoff_factor).to eq(2)
      expect(config.retry_interval_randomness).to eq(0.5)
    end

    it 'exposes a discoverable options API' do
      expect(described_class.options).to include(:request_timeout, :open_timeout, :stream_idle_timeout)
    end

    it 'declares no model-defaulting options (H4: model choice belongs to the router)' do
      expect(described_class.options).not_to include(
        :default_model, :default_embedding_model, :default_moderation_model,
        :default_image_model, :default_transcription_model
      )
    end

    it 'includes prompt caching configuration options' do
      expect(described_class.options).to include(:llm_cache_enabled, :cache_control_prefix_tokens)
    end

    it 'defaults llm_cache_enabled to true' do
      expect(config.llm_cache_enabled).to be true
    end

    it 'defaults cache_control_prefix_tokens to 4' do
      expect(config.cache_control_prefix_tokens).to eq(4)
    end
  end

  describe 'timeout settings' do
    around do |example|
      original = Legion::Settings.loader.settings[:extensions]
      example.run
    ensure
      Legion::Settings.loader.settings[:extensions] = original
    end

    it 'registers extension defaults once through native Settings at entrypoint load' do
      defaults = Legion::Settings.loader.merged_modules[:extensions][:llm]
      expect(defaults).to include(request_timeout: 300, open_timeout: 5, stream_idle_timeout: 300)
    end

    it 'reads already registered values without registering or merging defaults during construction' do
      allow(Legion::Settings).to receive(:merge_settings).and_call_original
      described_class.new
      described_class.new
      expect(Legion::Settings).not_to have_received(:merge_settings)
    end

    it 'uses extension-owned defaults and preserves configured timeout values' do
      Legion::Settings.loader.settings[:extensions] = { llm: { open_timeout: 7, stream_idle_timeout: 45, log_level: :debug } }
      Legion::Settings.merge_settings(:extensions, { llm: Legion::Extensions::Llm.default_settings })
      configured = described_class.new
      expect(configured.request_timeout).to eq(Legion::Extensions::Llm.default_settings[:request_timeout])
      expect(configured.open_timeout).to eq(7)
      expect(configured.stream_idle_timeout).to eq(45)
      expect(configured.log_level).to eq(Logger::DEBUG)
      configured.open_timeout = 9
      expect(configured.open_timeout).to eq(9)
    end
  end

  describe 'L5 — log defaults come from the settings system (no ENV reads)' do
    around do |example|
      original_extensions = Legion::Settings.loader.settings[:extensions]
      example.run
    ensure
      Legion::Settings.loader.settings[:extensions] = original_extensions
    end

    it 'defaults log_level to INFO and log_stream_debug to false when settings are unset' do
      Legion::Settings.loader.settings[:extensions] = {}
      expect(described_class.log_settings_defaults).to eq(level: Logger::INFO, stream_debug: false)
    end

    it 'reads log_level / log_stream_debug from extensions.llm settings' do
      Legion::Settings.loader.settings[:extensions] = { llm: { log_level: :debug, log_stream_debug: true } }
      expect(described_class.log_settings_defaults).to eq(level: Logger::DEBUG, stream_debug: true)
    end

    it 'raises on an unknown log_level name (configuration error, no fallback)' do
      Legion::Settings.loader.settings[:extensions] = { llm: { log_level: :bogus } }
      expect { described_class.log_settings_defaults }.to raise_error(NameError)
    end
  end

  describe '.register_provider_options' do
    after do
      # Clean up test options to avoid polluting other specs
      %i[test_api_key test_api_base].each do |key|
        described_class.send(:option_keys).delete(key)
        described_class.send(:defaults).delete(key)
        described_class.send(:remove_method, key) if described_class.method_defined?(key)
        described_class.send(:remove_method, :"#{key}=") if described_class.method_defined?(:"#{key}=")
      end
    end

    it 'registers new options that become accessible on instances' do
      described_class.register_provider_options(%i[test_api_key test_api_base])

      config = described_class.new
      expect(config).to respond_to(:test_api_key)
      expect(config).to respond_to(:test_api_base)
    end

    it 'adds registered options to the options list' do
      described_class.register_provider_options(%i[test_api_key test_api_base])

      expect(described_class.options).to include(:test_api_key, :test_api_base)
    end

    it 'is idempotent — duplicate registrations do not add duplicates' do
      described_class.register_provider_options(%i[test_api_key])
      described_class.register_provider_options(%i[test_api_key])

      count = described_class.options.count(:test_api_key)
      expect(count).to eq(1)
    end

    it 'accepts string keys and normalizes them to symbols' do
      described_class.register_provider_options(%w[test_api_key])

      expect(described_class.options).to include(:test_api_key)
    end
  end
end
