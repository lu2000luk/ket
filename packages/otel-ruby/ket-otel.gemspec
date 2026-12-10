require_relative "lib/ket_otel/version"

Gem::Specification.new do |s|
  s.name = "ket-otel"
  s.version = KetOtel::VERSION
  s.summary = "One-call OpenTelemetry for Ruby services sending traces and logs to Ket"
  s.license = "AGPL-3.0-only"
  s.authors = ["Ket"]
  s.files = Dir["lib/**/*.rb", "README.md"]
  s.required_ruby_version = ">= 3.1"
  s.add_dependency "opentelemetry-sdk", "1.14.0"
  s.add_dependency "opentelemetry-exporter-otlp", "0.37.1"
  s.add_dependency "opentelemetry-instrumentation-all", "0.103.0"
  s.add_dependency "opentelemetry-logs-sdk", "0.8.1"
  s.add_dependency "opentelemetry-exporter-otlp-logs", "0.7.1"
  s.add_development_dependency "minitest", "6.1.0"
end
