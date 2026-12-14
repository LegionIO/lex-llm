# frozen_string_literal: true

require 'legion/json'

require_relative '../errors/invalid_response_format'

module Legion
  module Extensions
    module Llm
      module Canonical
        # Provider-neutral execution control. Only explicit metadata is extensible.
        ResponseFormat = ::Data.define(:type, :schema, :name, :description, :strict, :metadata) do
          include Legion::Logging::Helper
          extend Legion::Logging::Helper

          def initialize(type:, schema: nil, name: nil, description: nil, strict: nil, metadata: {}) # rubocop:disable Metrics/ParameterLists
            invalid!(field: :type, constraint: :mode) unless (type.is_a?(::String) || type.is_a?(::Symbol)) && %w[text json_object json_schema].include?(type.to_s)
            type = type.to_sym
            if type == :json_schema
              invalid!(field: :schema, constraint: :object_required) unless schema.is_a?(::Hash)
              name = 'response' if name.nil?
              invalid!(field: :name, constraint: :nonempty_string) unless name.is_a?(::String) && !name.empty?
              invalid!(field: :description, constraint: :string) unless description.nil? || description.is_a?(::String)
              invalid!(field: :strict, constraint: :boolean) unless [nil, false, true].include?(strict)
            elsif [schema, name, description, strict].any? { |value| !value.nil? }
              invalid!(field: :type, constraint: :schema_controls_forbidden)
            end
            invalid!(field: :metadata, constraint: :object) unless metadata.is_a?(::Hash)
            super(type:, schema: json_copy(value: schema), name: json_copy(value: name),
                  description: json_copy(value: description), strict:, metadata: json_copy(value: metadata))
          end

          def self.build(type:, schema: nil, name: nil, description: nil, strict: nil, metadata: {}) # rubocop:disable Metrics/ParameterLists
            new(type:, schema:, name:, description:, strict:, metadata:)
          end

          def self.from_hash(source)
            raise Legion::Extensions::Llm::Errors::InvalidResponseFormat.new(constraint: :object) unless source.is_a?(::Hash)

            values = {}
            source.each do |key, value|
              member = (members.find { |candidate| candidate.to_s == key.to_s } if key.is_a?(::String) || key.is_a?(::Symbol))
              raise Legion::Extensions::Llm::Errors::InvalidResponseFormat.new(constraint: :unknown_control) unless member
              raise Legion::Extensions::Llm::Errors::InvalidResponseFormat.new(constraint: :duplicate_control) if values.key?(member)

              values[member] = value
            end
            raise Legion::Extensions::Llm::Errors::InvalidResponseFormat.new(field: :type, constraint: :required) unless values.key?(:type)

            new(**values)
          end

          def with(**changes)
            self.class.new(**to_h, **changes)
          end

          def to_h
            super.compact
          end

          def as_json(*)
            to_h
          end

          def to_json(*)
            Legion::JSON.dump(to_h)
          end

          private

          def invalid!(field:, constraint:)
            raise Legion::Extensions::Llm::Errors::InvalidResponseFormat.new(field:, constraint:)
          end

          def json_copy(value:, ancestors: {}.compare_by_identity)
            case value
            when nil, true, false, ::Integer
              value
            when ::Float
              invalid!(field: :schema, constraint: :finite_number) unless value.finite?
              value
            when ::String
              invalid!(field: :schema, constraint: :utf8) unless [Encoding::UTF_8, Encoding::US_ASCII].include?(value.encoding) && value.valid_encoding?
              value.encode(Encoding::UTF_8).freeze
            when ::Array, ::Hash
              invalid!(field: :schema, constraint: :cycle) if ancestors.key?(value)
              nested = ancestors.dup
              nested[value] = true
              return value.map { |item| json_copy(value: item, ancestors: nested) }.freeze if value.is_a?(::Array)

              value.each_with_object({}) do |(key, item), copy|
                invalid!(field: :schema, constraint: :string_key) unless key.is_a?(::String) || key.is_a?(::Symbol)
                normalized = json_copy(value: key.to_s, ancestors: nested)
                invalid!(field: :schema, constraint: :duplicate_key) if copy.key?(normalized)
                copy[normalized] = json_copy(value: item, ancestors: nested)
              end.freeze
            else
              invalid!(field: :schema, constraint: :json_value)
            end
          end
        end
      end
    end
  end
end
