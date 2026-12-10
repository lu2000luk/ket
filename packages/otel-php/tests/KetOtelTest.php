<?php

declare(strict_types=1);

namespace Ket\Otel\Tests;

use Ket\Otel\KetOtel;
use OpenTelemetry\API\Globals;
use PHPUnit\Framework\TestCase;

/** KetOtel against a mock Ket (`php -S` with tests/router.php): settings, opt-outs, a smoke span with the 21 §6.1 resource. */
final class KetOtelTest extends TestCase
{
    private static $proc;
    private static string $host;
    private static string $log;
    private static string $tracing;

    public static function setUpBeforeClass(): void
    {
        $s = stream_socket_server('tcp://127.0.0.1:0');
        $port = (int) substr(strrchr(stream_socket_get_name($s, false), ':'), 1);
        fclose($s);
        self::$log = tempnam(sys_get_temp_dir(), 'ketlog');
        self::$tracing = tempnam(sys_get_temp_dir(), 'kettr');
        self::$host = "http://127.0.0.1:{$port}";
        self::$proc = proc_open(
            [PHP_BINARY, '-S', "127.0.0.1:{$port}", __DIR__ . '/router.php'],
            [1 => ['file', 'php://stderr', 'w'], 2 => ['file', 'php://stderr', 'w']],
            $pipes,
            null,
            ['KET_MOCK_LOG' => self::$log, 'KET_MOCK_TRACING' => self::$tracing] + getenv(),
        );
        for ($i = 0; $i < 50 && @fsockopen('127.0.0.1', $port) === false; $i++) {
            usleep(100_000);
        }
    }

    public static function tearDownAfterClass(): void
    {
        proc_terminate(self::$proc);
        @unlink(self::$log);
        @unlink(self::$tracing);
    }

    protected function setUp(): void
    {
        file_put_contents(self::$log, '');
        file_put_contents(self::$tracing, '{"enabled":true,"sample":0.5,"service":"billing"}');
        KetOtel::reset();
    }

    private function got(): array
    {
        return array_map(fn ($l) => json_decode($l, true), array_filter(explode("\n", file_get_contents(self::$log))));
    }

    public function testSettingsFromTheBootstrap(): void
    {
        $s = KetOtel::settings(['key' => 'ket_sk_1', 'host' => self::$host . '/', 'version' => '1.2.3']);
        $this->assertSame(self::$host . '/otlp/v1', $s['endpoint']);
        $this->assertSame('Bearer ket_sk_1', $s['authorization']);
        $this->assertSame(0.5, $s['sample']);
        $this->assertSame('billing', $s['resource']['service.name']);
        $this->assertSame('1.2.3', $s['resource']['service.version']);
        $this->assertSame('sdk:php', $s['resource']['ket.source']);
        $r = $this->got()[0];
        $this->assertSame('/f/v1/bootstrap', $r['path']);
        $this->assertSame('Bearer ket_sk_1', $r['authorization']);
    }

    public function testOff(): void
    {
        $this->assertNull(KetOtel::settings(['host' => self::$host]));
        $this->assertNull(KetOtel::settings(['key' => 'k', 'host' => self::$host, 'tracing' => false]));
        file_put_contents(self::$tracing, '{"enabled":false}');
        $this->assertNull(KetOtel::settings(['key' => 'k', 'host' => self::$host]));
        $this->assertFalse(KetOtel::init(['key' => 'k', 'host' => self::$host]));
        // Ket unreachable: the defaults
        $this->assertSame(1.0, KetOtel::settings(['key' => 'k', 'host' => 'http://127.0.0.1:9'])['sample']);
    }

    public function testSmokeSpanReachesTheOtlpEndpoint(): void
    {
        $this->assertTrue(KetOtel::init([
            'key' => 'ket_sk_smoke', 'host' => self::$host, 'version' => '2.0.0', 'environment' => 'test', 'sample' => 1.0,
        ]));
        Globals::tracerProvider()->getTracer('smoke')->spanBuilder('checkout.pay')->startSpan()->end();
        Globals::tracerProvider()->forceFlush();
        $post = array_values(array_filter($this->got(), fn ($r) => $r['method'] === 'POST' && $r['path'] === '/otlp/v1/traces'));
        $this->assertCount(1, $post);
        $this->assertSame('Bearer ket_sk_smoke', $post[0]['authorization']);
        $body = base64_decode($post[0]['body']);
        foreach (['checkout.pay', 'service.version', '2.0.0', 'deployment.environment.name', 'ket.source', 'sdk:php', 'billing'] as $s) {
            $this->assertStringContainsString($s, $body);
        }
    }
}
