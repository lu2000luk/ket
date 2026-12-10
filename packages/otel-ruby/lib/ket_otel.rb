# One-call OpenTelemetry for Ruby services sending to Ket (plan 21 §6.4).
#
#   require "ket_otel"
#   KetOtel.configure(key: ENV["KET_SECRET_KEY"], host: "https://ket.example.com")
#
# Reads the env's tracing settings from GET /f/v1/bootstrap once, then configures the upstream SDK through its
# OTEL_* variables (a variable already set wins): OTLP/HTTP to <host>/otlp/v1/{traces,logs} with the key, the
# 21 §6.1 resource (ket.source=sdk:ruby), a parent-based ratio sampler, every installed instrumentation (use_all)
# and the logs SDK when it is installed. Returns true when tracing is on.
require "json"
require "net/http"
require "uri"
require_relative "ket_otel/version"

module KetOtel
  module_function

  # The env's tracing settings from the bootstrap (nil when Ket cannot be reached).
  def env_settings(host, key)
    uri = URI("#{host}/f/v1/bootstrap")
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 5) do |h|
      h.get(uri.request_uri, "authorization" => "Bearer #{key}")
    end
    return nil unless res.is_a?(Net::HTTPSuccess)

    t = JSON.parse(res.body)["tracing"]
    t.is_a?(Hash) ? t : nil
  rescue StandardError
    nil
  end

  # What configure sets: nil when tracing is off.
  def settings(key: nil, host: nil, service: nil, version: nil, environment: nil, sample: nil, tracing: true,
               env_settings: true)
    key ||= ENV["KET_SECRET_KEY"] || ENV["KET_KEY"]
    host = (host || ENV["KET_HOST"]).to_s.chomp("/")
    return nil if !tracing || ENV["OTEL_SDK_DISABLED"].to_s.downcase == "true" || key.nil? || host.empty?

    env = env_settings ? self.env_settings(host, key) : nil
    return nil if env && env["enabled"] == false

    env ||= {}
    resource = {
      "service.version" => version,
      "deployment.environment.name" => environment,
      "telemetry.distro.name" => "ket-otel",
      "telemetry.distro.version" => VERSION,
      "ket.source" => "sdk:ruby"
    }.compact
    {
      endpoint: "#{host}/otlp/v1",
      key: key,
      sample: (sample || env["sample"] || 1.0).to_f,
      service: service || env["service"],
      resource: resource
    }
  end

  # The OTEL_* variables for these settings.
  def env_for(s)
    attrs = s[:resource].map { |k, v| "#{k}=#{v.to_s.gsub(' ', '%20')}" }.join(",")
    env = {
      "OTEL_TRACES_EXPORTER" => "otlp",
      "OTEL_LOGS_EXPORTER" => "otlp",
      "OTEL_EXPORTER_OTLP_PROTOCOL" => "http/protobuf",
      "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT" => "#{s[:endpoint]}/traces",
      "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT" => "#{s[:endpoint]}/logs",
      "OTEL_EXPORTER_OTLP_HEADERS" => "authorization=Bearer%20#{s[:key]}",
      "OTEL_TRACES_SAMPLER" => "parentbased_traceidratio",
      "OTEL_TRACES_SAMPLER_ARG" => s[:sample].to_s
    }
    env["OTEL_SERVICE_NAME"] = s[:service] if s[:service]
    # Ket's attributes go first: a key also in OTEL_RESOURCE_ATTRIBUTES is overridden by the later one
    env["OTEL_RESOURCE_ATTRIBUTES"] = [attrs, ENV["OTEL_RESOURCE_ATTRIBUTES"]].compact.reject(&:empty?).join(",")
    env
  end

  def configure(**opts, &block)
    s = settings(**opts)
    return false unless s

    env_for(s).each { |k, v| k == "OTEL_RESOURCE_ATTRIBUTES" ? ENV[k] = v : ENV[k] ||= v }
    require "opentelemetry/sdk"
    require "opentelemetry/exporter/otlp"
    optional("opentelemetry-logs-sdk")
    optional("opentelemetry-exporter-otlp-logs")
    instrument = optional("opentelemetry/instrumentation/all")
    OpenTelemetry::SDK.configure do |c|
      c.use_all if instrument
      block&.call(c)
    end
    true
  end

  def optional(lib)
    require lib
    true
  rescue LoadError
    false
  end
end
