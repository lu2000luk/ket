# KetOtel against a mock Ket (bootstrap + OTLP receiver): settings, the OTEL_* variables, and a smoke span with the
# 21 §6.1 resource (skipped when the OpenTelemetry gems are not installed).
require "minitest/autorun"
require "socket"
require "json"
require_relative "../lib/ket_otel"

class MockKet
  attr_reader :got
  attr_accessor :tracing

  def initialize
    @srv = TCPServer.new("127.0.0.1", 0)
    @got = Queue.new
    @tracing = { "enabled" => true, "sample" => 0.5, "service" => "billing" }
    @thread = Thread.new { loop { serve(@srv.accept) } }
  end

  def host = "http://127.0.0.1:#{@srv.addr[1]}"

  def close
    @thread.kill
    @srv.close
  end

  private

  def serve(c)
    line = c.gets or return
    method, path, = line.split(" ")
    headers = {}
    while (h = c.gets) && h != "\r\n"
      k, v = h.chomp.split(": ", 2)
      headers[k.downcase] = v
    end
    body = c.read(headers["content-length"].to_i)
    @got << [method, path, headers, body]
    out = method == "GET" ? JSON.generate("tracing" => @tracing) : ""
    c.write("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{out.bytesize}\r\nconnection: close\r\n\r\n#{out}")
  ensure
    c.close
  end
end

class KetOtelTest < Minitest::Test
  def setup
    @ket = MockKet.new
    @saved = ENV.to_h
    ENV.keys.grep(/\A(OTEL_|KET_)/).each { |k| ENV.delete(k) }
  end

  def teardown
    @ket.close
    ENV.replace(@saved)
  end

  def test_settings_from_the_bootstrap
    s = KetOtel.settings(key: "ket_sk_1", host: "#{@ket.host}/", version: "1.2.3")
    assert_equal "#{@ket.host}/otlp/v1", s[:endpoint]
    assert_equal 0.5, s[:sample]
    assert_equal "billing", s[:service]
    assert_equal "sdk:ruby", s[:resource]["ket.source"]
    assert_equal "1.2.3", s[:resource]["service.version"]
    _, path, headers, = @ket.got.pop
    assert_equal "/f/v1/bootstrap", path
    assert_equal "Bearer ket_sk_1", headers["authorization"]
  end

  def test_off
    assert_nil KetOtel.settings(host: @ket.host)
    assert_nil KetOtel.settings(key: "k", host: @ket.host, tracing: false)
    ENV["OTEL_SDK_DISABLED"] = "true"
    assert_nil KetOtel.settings(key: "k", host: @ket.host)
    ENV.delete("OTEL_SDK_DISABLED")
    @ket.tracing = { "enabled" => false }
    assert_nil KetOtel.settings(key: "k", host: @ket.host)
    assert_equal false, KetOtel.configure(key: "k", host: @ket.host)
    # Ket unreachable: the defaults
    assert_equal 1.0, KetOtel.settings(key: "k", host: "http://127.0.0.1:9")[:sample]
  end

  def test_otel_variables
    ENV["OTEL_RESOURCE_ATTRIBUTES"] = "team=pay"
    env = KetOtel.env_for(KetOtel.settings(key: "ket_sk_1", host: @ket.host, environment: "prod"))
    assert_equal "#{@ket.host}/otlp/v1/traces", env["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"]
    assert_equal "authorization=Bearer%20ket_sk_1", env["OTEL_EXPORTER_OTLP_HEADERS"]
    assert_equal "parentbased_traceidratio", env["OTEL_TRACES_SAMPLER"]
    assert_equal "0.5", env["OTEL_TRACES_SAMPLER_ARG"]
    assert_equal "billing", env["OTEL_SERVICE_NAME"]
    assert_includes env["OTEL_RESOURCE_ATTRIBUTES"], "deployment.environment.name=prod"
    assert env["OTEL_RESOURCE_ATTRIBUTES"].end_with?(",team=pay")
  end

  def test_smoke_span_reaches_the_otlp_endpoint
    begin
      require "opentelemetry/sdk"
    rescue LoadError
      skip "OpenTelemetry gems not installed"
    end
    assert KetOtel.configure(key: "ket_sk_smoke", host: @ket.host, version: "2.0.0", environment: "test", sample: 1.0)
    OpenTelemetry.tracer_provider.tracer("smoke").in_span("checkout.pay") { nil }
    OpenTelemetry.tracer_provider.force_flush
    posts = []
    posts << @ket.got.pop until posts.any? { |g| g[0] == "POST" && g[1] == "/otlp/v1/traces" }
    _, _, headers, body = posts.last
    assert_equal "Bearer ket_sk_smoke", headers["authorization"]
    %w[checkout.pay service.version 2.0.0 deployment.environment.name ket.source sdk:ruby billing].each do |s|
      assert_includes body.b, s.b
    end
  ensure
    OpenTelemetry.tracer_provider.shutdown if defined?(OpenTelemetry::SDK)
  end
end
