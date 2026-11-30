# frozen_string_literal: true

require 'spec_helper'
require 'faraday/net_http'
require 'faraday/typhoeus'
require 'legion/settings'
require 'legion/transport'
require_relative '../../../../support/tls_endpoint'

# Load the production module per example to isolate the helper stub.
RSpec.describe 'Legion::Extensions::Llm::Discovery::Pipeline TLS' do # rubocop:disable RSpec/DescribeClass
  before do
    # TODO: Remove this spec-local helper stub when extension helpers are available without legionio.
    stub_const('Legion::Extensions::Helpers::Lex', Module.new { include Legion::Logging::Helper })
    stub_const('Legion::Extensions::Llm::Discovery::Pipeline', Module.new)
    load File.join(Gem.loaded_specs.fetch('lex-llm').full_gem_path, 'lib/legion/extensions/llm/discovery/pipeline.rb')
  end

  around do |example|
    saved = Legion::Settings.loader.settings[:extensions]
    Legion::Settings.loader.settings[:extensions] = { llm: Legion::Extensions::Llm.default_settings }
    example.run
  ensure
    if saved.nil?
      Legion::Settings.loader.settings.delete(:extensions)
    else
      Legion::Settings.loader.settings[:extensions] = saved
    end
  end

  let(:runner) do
    Class.new do
      include Legion::Extensions::Llm::Discovery::Pipeline

      def provider_family = :tls_probe
    end.new
  end
  let(:endpoint) { SpecSupport::TlsEndpoint.new(body: { data: [{ id: 'catalog-model' }] }) }
  let(:instance_cfg) { { base_url: endpoint.url, credentials: { api_key: 'discovery-fixture' } } }

  after { endpoint.close }

  { net_http: Faraday::SSLError, typhoeus: Faraday::ConnectionFailed }.each do |adapter, error_class|
    context "with the #{adapter} adapter" do
      before { allow(Faraday).to receive(:default_adapter).and_return(adapter) }

      context 'with the shared default verification policy' do
        let(:endpoint) do
          SpecSupport::TlsEndpoint.new(subject_alt_name: 'DNS:wrong.example.test', body: { data: [{ id: 'catalog-model' }] })
        end

        it 'fetches the actual catalog through an untrusted and wrong-host certificate' do
          expect(runner.fetch_raw_models(instance_cfg: instance_cfg)).to eq([{ id: 'catalog-model' }])
          endpoint.finish

          expect(endpoint.requests.size).to eq(1)
          expect(endpoint.requests.first).to start_with("GET /v1/models HTTP/1.1\r\n")
          expect(endpoint.requests.first).to match(/^Authorization: Bearer discovery-fixture\r?$/i)
        end

        it 'uses the same policy for the readiness request' do
          result = runner.check_health(instance_cfg: instance_cfg)
          endpoint.finish

          expect(result).to be_ready
          expect(endpoint.requests.first).to start_with("GET /health HTTP/1.1\r\n")
          expect(endpoint.requests.first).to match(/^Authorization: Bearer discovery-fixture\r?$/i)
        end
      end

      context 'with verification enabled in shared settings' do
        before { Legion::Settings.loader.settings[:extensions][:llm][:ssl][:verify] = true }

        it 'rejects an untrusted catalog peer before transmitting credentials' do
          expect { runner.fetch_raw_models(instance_cfg: instance_cfg) }.to raise_error(error_class)
          endpoint.finish

          expect(endpoint.requests).to be_empty
        end

        it 'reports the untrusted readiness peer as not ready without sending credentials' do
          result = runner.check_health(instance_cfg: instance_cfg)
          endpoint.finish

          expect(result).not_to be_ready
          expect(result.metadata).to include(error_class: error_class.name)
          expect(endpoint.requests).to be_empty
        end

        it 'accepts a catalog peer through an explicitly trusted matching CA' do
          allow(runner).to receive(:build_connection).and_wrap_original do |original, **args|
            original.call(**args).tap { |connection| connection.ssl.ca_file = endpoint.ca_file.path }
          end

          expect(runner.fetch_raw_models(instance_cfg: instance_cfg)).to eq([{ id: 'catalog-model' }])
          endpoint.finish

          expect(endpoint.requests.size).to eq(1)
        end
      end

      context 'with verification enabled and an explicitly trusted wrong-host certificate' do
        let(:endpoint) { SpecSupport::TlsEndpoint.new(subject_alt_name: 'DNS:wrong.example.test') }

        before { Legion::Settings.loader.settings[:extensions][:llm][:ssl][:verify] = true }

        it 'still rejects the catalog peer before transmitting credentials' do
          allow(runner).to receive(:build_connection).and_wrap_original do |original, **args|
            original.call(**args).tap { |connection| connection.ssl.ca_file = endpoint.ca_file.path }
          end

          expect { runner.fetch_raw_models(instance_cfg: instance_cfg) }.to raise_error(error_class)
          endpoint.finish

          expect(endpoint.requests).to be_empty
        end
      end
    end
  end
end
