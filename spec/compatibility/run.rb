# frozen_string_literal: true

require 'bundler'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'uri'
require 'net/http'
require 'legion/json'

root = File.expand_path('../..', __dir__)
output = File.expand_path(ENV.fetch('LEX_LLM_COMPAT_OUTPUT', 'tmp/compatibility'), root)
FileUtils.mkdir_p(output)
candidate_path = File.expand_path(ENV.fetch('LEX_LLM_COMPAT_CANDIDATE_PATH', root), root)
bundle_path = ENV.fetch('BUNDLE_PATH', nil)
failures = []

profiles = {
  'baseline' => File.expand_path(ENV.fetch('LEX_LLM_COMPAT_BASELINE_GEMFILE', 'gemfiles/compat/released.gemfile'), root),
  'candidate' => File.expand_path(ENV.fetch('LEX_LLM_COMPAT_CANDIDATE_GEMFILE', 'gemfiles/compat/candidate.gemfile'), root),
  'rollback' => File.expand_path(ENV.fetch('LEX_LLM_COMPAT_ROLLBACK_GEMFILE', 'gemfiles/compat/rollback.gemfile'), root)
}

def openai_fixture_failure
  uri = URI('https://rubygems.org/api/v2/rubygems/lex-llm-openai/versions/0.6.7.json')
  response = Net::HTTP.get_response(uri)
  return nil if response.is_a?(Net::HTTPSuccess)

  "missing required released fixture lex-llm-openai 0.6.7 (RubyGems HTTP #{response.code})"
rescue StandardError => e
  "unable to verify required released fixture lex-llm-openai 0.6.7: #{e.class}: #{e.message}"
end
openai_path = ENV.fetch('LEX_LLM_COMPAT_OPENAI_PATH', nil)
openai_failure = openai_fixture_failure
if openai_failure.nil?
  %w[baseline candidate rollback].each do |shared_profile|
    fixture = shared_profile == 'baseline' ? 'openai.gemfile' : "openai-#{shared_profile}.gemfile"
    gemfile = File.expand_path("gemfiles/compat/#{fixture}", root)
    if openai_path && File.directory?(openai_path) && File.file?("#{gemfile}.lock")
      profiles["openai-#{shared_profile}"] = gemfile
    else
      failures << "openai-#{shared_profile}: artifact is published but immutable extracted fixture or lock is missing"
    end
  end
else
  failures << "openai: #{openai_failure}"
end

profiles.each do |profile, gemfile|
  unless File.file?(gemfile)
    failures << "#{profile}: missing fixture Gemfile #{gemfile}"
    next
  end

  FileUtils.rm_f(File.join(output, "#{profile}.payloads.json"))

  Dir.mktmpdir("lex55-#{profile}-home-") do |home|
    settings = File.join(home, 'settings')
    FileUtils.mkdir_p(settings)
    env = {
      'BUNDLE_GEMFILE' => gemfile,
      'BUNDLE_LOCKFILE' => "#{gemfile}.lock",
      'BUNDLE_PATH' => bundle_path,
      'HOME' => home,
      'LEX_LLM_COMPAT_PROFILE' => profile,
      'LEX_LLM_COMPAT_ROOT' => root,
      'LEX_LLM_COMPAT_OUTPUT' => output,
      'LEX_LLM_COMPAT_CANDIDATE_PATH' => candidate_path,
      'LEGION_SETTINGS_HOME' => settings,
      'AWS_EC2_METADATA_DISABLED' => 'true',
      'AWS_SHARED_CREDENTIALS_FILE' => File.join(home, 'absent'),
      'AWS_CONFIG_FILE' => File.join(home, 'absent'),
      'AWS_WEB_IDENTITY_TOKEN_FILE' => File.join(home, 'absent'),
      'RUBYLIB' => nil
    }
    env['LEX_LLM_COMPAT_OPENAI_PATH'] = openai_path if profile.start_with?('openai-')
    Bundler.with_unbundled_env do
      stdout, stderr, status = Open3.capture3(
        env, RbConfig.ruby, '-rbundler/setup', File.join(__dir__, 'child.rb'), chdir: root
      )
      File.write(File.join(output, "#{profile}.stdout.log"), stdout)
      File.write(File.join(output, "#{profile}.stderr.log"), stderr)
      failures << "#{profile}: exit #{status.exitstatus}; inspect #{output}/#{profile}.*" unless status.success?
    end
  end
end
def normalized_old_executor(artifact)
  old = artifact[:old_executor]
  return nil unless old.is_a?(Hash)
  return nil unless old[:sync].is_a?(Hash) && old[:stream].is_a?(Hash) && old[:stream_chunks].is_a?(Array)
  return nil unless %i[text stop non_success].all? { |key| old[:sync].key?(key) && old[:stream].key?(key) }

  {
    sync: old[:sync],
    stream: old[:stream],
    stream_chunks: old[:stream_chunks].map { |chunk| chunk.except(:timestamp) }
  }
end

def valid_refusal_projection?(projections)
  return false unless projections.is_a?(Hash)

  expected = {
    explicit: { text: 'declined', stop: :error },
    empty: { text: '', stop: :error },
    terminal: { text: 'declined', stop: :error },
    limited: { text: 'declined', stop: :max_tokens }
  }
  expected.all? do |name, outcome|
    projection = normalized_old_executor(old_executor: projections[name])
    next false unless projection

    results_match = %i[sync stream].all? do |mode|
      result = projection.fetch(mode)
      result[:text] == outcome[:text] && result.dig(:stop, :reason).to_s == outcome[:stop].to_s &&
        result[:non_success] == true
    end
    chunks = projection.fetch(:stream_chunks)
    text = chunks.select { |chunk| chunk[:type].to_s == 'text_delta' }.map { |chunk| chunk[:delta] }.join
    terminals = chunks.select { |chunk| chunk[:type].to_s == 'done' }
    results_match && text == outcome[:text] && terminals.size == 1 &&
      terminals.first[:stop_reason].to_s == outcome[:stop].to_s &&
      chunks.none? { |chunk| chunk[:type].to_s == 'refusal_delta' }
  end
end

def signed_v3_execution(artifact)
  execution = artifact.dig(:protocol, :v3, :execution)
  return nil unless execution.is_a?(Hash)
  return nil unless execution[:calls].is_a?(Integer) && execution[:calls].positive?
  return nil unless execution[:reply_protocol_version] == 3
  return nil unless execution[:text].is_a?(String) && execution[:reply_text] == execution[:text]

  execution
end

artifacts = profiles.keys.to_h do |profile|
  path = File.join(output, "#{profile}.payloads.json")
  [profile, File.file?(path) ? Legion::JSON.parse(File.read(path)) : nil]
end
families = ['']
families << 'openai-' if profiles.keys.any? { |profile| profile.start_with?('openai-') }
families.each do |prefix|
  baseline_name = "#{prefix}baseline"
  baseline = artifacts[baseline_name]
  failures << "#{baseline_name}: missing non-empty legacy payload evidence" if baseline.nil? || !baseline[:legacy_payloads].is_a?(Array) || baseline[:legacy_payloads].empty?
  baseline_old = baseline && normalized_old_executor(baseline)
  failures << "#{baseline_name}: missing old Executor sync/stream evidence" unless baseline_old
  baseline_execution = baseline && signed_v3_execution(baseline)
  failures << "#{baseline_name}: missing signed v3 execution/reply evidence" unless baseline_execution

  %w[candidate rollback].each do |shared_profile|
    profile = "#{prefix}#{shared_profile}"
    other = artifacts[profile]
    if other.nil? || !other[:legacy_payloads].is_a?(Array) || other[:legacy_payloads].empty?
      failures << "#{profile}: missing non-empty legacy payload evidence"
      next
    end
    failures << "#{profile}: released consumer payloads differ from baseline" if baseline &&
                                                                                 other[:legacy_payloads] != baseline[:legacy_payloads]

    other_old = normalized_old_executor(other)
    failures << "#{profile}: old Executor sync/stream evidence is incomplete" unless other_old
    failures << "#{profile}: old Executor fields or ordinary stream chunks differ from baseline" if baseline_old && other_old && other_old != baseline_old
    failures << "#{profile}: upgraded provider refusal projection is not readable by the released Executor" if prefix.empty? && !valid_refusal_projection?(other[:refusal_projection])

    other_execution = signed_v3_execution(other)
    failures << "#{profile}: signed v3 execution/reply evidence is incomplete" unless other_execution
    failures << "#{profile}: signed v3 execution/reply differs from baseline" if baseline_execution && other_execution && other_execution != baseline_execution
  end
end

File.write(File.join(output, 'matrix.json'), Legion::JSON.pretty_generate(profiles:, failures:))
warn failures.join("\n") unless failures.empty?
exit(failures.empty? ? 0 : 1)
