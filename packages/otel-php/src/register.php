<?php

declare(strict_types=1);

// Composer autoload registration (21 §6.4): on when the key and host are in the environment
if (getenv('KET_OTEL_AUTOLOAD') !== 'false' && getenv('KET_SECRET_KEY') && getenv('KET_HOST')
    && class_exists(\OpenTelemetry\SDK\Sdk::class)) {
    \Ket\Otel\KetOtel::init();
}
