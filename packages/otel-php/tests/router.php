<?php
// The mock Ket for `php -S`: GET /f/v1/bootstrap answers KET_MOCK_TRACING, every request is appended to KET_MOCK_LOG.
$log = getenv('KET_MOCK_LOG');
$body = file_get_contents('php://input');
file_put_contents($log, json_encode([
    'method' => $_SERVER['REQUEST_METHOD'],
    'path' => $_SERVER['REQUEST_URI'],
    'authorization' => $_SERVER['HTTP_AUTHORIZATION'] ?? null,
    'body' => base64_encode($body),
]) . "\n", FILE_APPEND | LOCK_EX);
if ($_SERVER['REQUEST_METHOD'] === 'GET') {
    header('content-type: application/json');
    echo '{"tracing":' . file_get_contents(getenv('KET_MOCK_TRACING')) . '}';
}
