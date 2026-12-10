<?php

declare(strict_types=1);

namespace Ket\Otel;

use OpenTelemetry\API\Common\Time\Clock;
use OpenTelemetry\Contrib\Otlp\LogsExporter;
use OpenTelemetry\Contrib\Otlp\OtlpHttpTransportFactory;
use OpenTelemetry\Contrib\Otlp\SpanExporter;
use OpenTelemetry\SDK\Common\Attribute\Attributes;
use OpenTelemetry\SDK\Logs\LoggerProvider;
use OpenTelemetry\SDK\Logs\Processor\BatchLogRecordProcessor;
use OpenTelemetry\SDK\Resource\Detectors\Environment;
use OpenTelemetry\SDK\Resource\ResourceInfo;
use OpenTelemetry\SDK\Resource\ResourceInfoFactory;
use OpenTelemetry\SDK\Sdk;
use OpenTelemetry\SDK\Trace\Sampler\ParentBased;
use OpenTelemetry\SDK\Trace\Sampler\TraceIdRatioBasedSampler;
use OpenTelemetry\SDK\Trace\SpanProcessor\BatchSpanProcessor;
use OpenTelemetry\SDK\Trace\TracerProvider;
use OpenTelemetry\API\Trace\Propagation\TraceContextPropagator;

/**
 * One-call OpenTelemetry for PHP services sending to Ket (plan 21 §6.4). `KetOtel::init()` runs from Composer's
 * autoload when KET_SECRET_KEY and KET_HOST are set (KET_OTEL_AUTOLOAD=false skips it); call it yourself with
 * options otherwise. It reads the env's tracing settings from GET /f/v1/bootstrap once, exports spans and logs over
 * OTLP/HTTP protobuf to <host>/otlp/v1/{traces,logs} with the key, sets the 21 §6.1 resource (ket.source=sdk:php)
 * and a parent-based ratio sampler, and registers the SDK globally, where the ext-opentelemetry auto-instrumentation
 * packages find it. OTEL_* variables win.
 */
final class KetOtel
{
    public const VERSION = '0.1.0';

    private static bool $done = false;

    /** @param array{key?: string, host?: string, service?: string, version?: string, environment?: string, sample?: float, tracing?: bool, env_settings?: bool, logs?: bool} $o */
    public static function init(array $o = []): bool
    {
        if (self::$done) {
            return true;
        }
        $s = self::settings($o);
        if ($s === null) {
            return false;
        }
        $resource = ResourceInfoFactory::defaultResource()
            ->merge(ResourceInfo::create(Attributes::create($s['resource'])))
            // OTEL_RESOURCE_ATTRIBUTES wins over Ket's attributes
            ->merge((new Environment())->getResource());
        $sampler = self::env('OTEL_TRACES_SAMPLER') === null
            ? new ParentBased(new TraceIdRatioBasedSampler($s['sample']))
            : null;
        $tp = TracerProvider::builder()
            ->setResource($resource)
            ->addSpanProcessor(BatchSpanProcessor::builder(new SpanExporter(self::transport($s, 'traces')))->build());
        if ($sampler !== null) {
            $tp->setSampler($sampler);
        }
        $sdk = Sdk::builder()
            ->setTracerProvider($tp->build())
            ->setPropagator(TraceContextPropagator::getInstance())
            ->setAutoShutdown(true);
        if ($o['logs'] ?? true) {
            $sdk->setLoggerProvider(LoggerProvider::builder()
                ->setResource($resource)
                ->addLogRecordProcessor(new BatchLogRecordProcessor(new LogsExporter(self::transport($s, 'logs')), Clock::getDefault()))
                ->build());
        }
        $sdk->buildAndRegisterGlobal();
        self::$done = true;
        return true;
    }

    /**
     * What init configures; null when tracing is off.
     *
     * @return array{endpoint: string, authorization: string, sample: float, resource: array<string, string>}|null
     */
    public static function settings(array $o = []): ?array
    {
        $key = $o['key'] ?? self::env('KET_SECRET_KEY') ?? self::env('KET_KEY');
        $host = rtrim((string) ($o['host'] ?? self::env('KET_HOST') ?? ''), '/');
        if (($o['tracing'] ?? true) === false || strtolower((string) self::env('OTEL_SDK_DISABLED')) === 'true'
            || $key === null || $host === '') {
            return null;
        }
        $env = ($o['env_settings'] ?? true) ? self::envSettings($host, $key) : null;
        if (is_array($env) && ($env['enabled'] ?? null) === false) {
            return null;
        }
        $env ??= [];
        $service = $o['service'] ?? $env['service'] ?? null;
        $resource = array_filter([
            'service.name' => self::env('OTEL_SERVICE_NAME') === null ? $service : null,
            'service.version' => $o['version'] ?? null,
            'deployment.environment.name' => $o['environment'] ?? null,
            'telemetry.distro.name' => 'ket/otel',
            'telemetry.distro.version' => self::VERSION,
            'ket.source' => 'sdk:php',
        ], static fn ($v) => $v !== null && $v !== '');
        return [
            'endpoint' => $host . '/otlp/v1',
            'authorization' => 'Bearer ' . $key,
            'sample' => (float) ($o['sample'] ?? $env['sample'] ?? 1.0),
            'resource' => $resource,
        ];
    }

    /** The env's tracing settings from GET /f/v1/bootstrap (null when Ket cannot be reached). */
    public static function envSettings(string $host, string $key): ?array
    {
        $ctx = stream_context_create(['http' => [
            'method' => 'GET',
            'header' => "authorization: Bearer {$key}\r\n",
            'timeout' => 5,
            'ignore_errors' => false,
        ]]);
        $body = @file_get_contents($host . '/f/v1/bootstrap', false, $ctx);
        if ($body === false) {
            return null;
        }
        $j = json_decode($body, true);
        return is_array($j) && is_array($j['tracing'] ?? null) ? $j['tracing'] : null;
    }

    /** @internal for the tests */
    public static function reset(): void
    {
        self::$done = false;
    }

    private static function transport(array $s, string $signal)
    {
        $up = strtoupper($signal);
        $endpoint = self::env("OTEL_EXPORTER_OTLP_{$up}_ENDPOINT")
            ?? (($e = self::env('OTEL_EXPORTER_OTLP_ENDPOINT')) !== null ? "{$e}/v1/{$signal}" : "{$s['endpoint']}/{$signal}");
        $headers = self::env("OTEL_EXPORTER_OTLP_{$up}_HEADERS") === null && self::env('OTEL_EXPORTER_OTLP_HEADERS') === null
            ? ['authorization' => $s['authorization']]
            : [];
        return (new OtlpHttpTransportFactory())->create($endpoint, 'application/x-protobuf', $headers);
    }

    private static function env(string $name): ?string
    {
        $v = $_SERVER[$name] ?? getenv($name);
        return is_string($v) && $v !== '' ? $v : null;
    }
}
