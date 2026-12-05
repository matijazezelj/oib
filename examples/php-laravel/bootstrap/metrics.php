<?php
/**
 * Prometheus Metrics Bootstrap
 *
 * PHP keeps nothing between requests, so the counters live in a small JSON
 * file guarded by flock(), shared by every request of this container. They
 * reset when the container is recreated, like any process-local counter.
 * For production, use promphp/prometheus_client_php with a Redis or APCu backend.
 */

const METRICS_FILE = '/tmp/oib-php-metrics.json';

/**
 * Run $fn on the stored metrics under an exclusive lock and save the result.
 */
function updateMetrics(callable $fn): void {
    $fh = @fopen(METRICS_FILE, 'c+');
    if ($fh === false) {
        return; // metrics are best effort; never fail the request
    }
    try {
        flock($fh, LOCK_EX);
        $data = json_decode(stream_get_contents($fh) ?: '', true);
        if (!is_array($data)) {
            $data = ['requests_total' => [], 'request_duration' => []];
        }
        $data = $fn($data);
        ftruncate($fh, 0);
        rewind($fh);
        fwrite($fh, json_encode($data));
        fflush($fh);
    } finally {
        flock($fh, LOCK_UN);
        fclose($fh);
    }
}

function readMetrics(): array {
    $fh = @fopen(METRICS_FILE, 'r');
    if ($fh === false) {
        return ['requests_total' => [], 'request_duration' => []];
    }
    flock($fh, LOCK_SH);
    $data = json_decode(stream_get_contents($fh) ?: '', true);
    flock($fh, LOCK_UN);
    fclose($fh);
    return is_array($data) ? $data : ['requests_total' => [], 'request_duration' => []];
}

/**
 * Record request metrics
 */
function recordRequestMetrics(string $method, string $path, int $status, float $duration): void {
    $key = "{$method}|{$path}|{$status}";
    updateMetrics(function (array $m) use ($key, $duration): array {
        $m['requests_total'][$key] = ($m['requests_total'][$key] ?? 0) + 1;
        $d = $m['request_duration'][$key] ?? ['sum' => 0, 'count' => 0];
        $d['sum'] += $duration;
        $d['count']++;
        $m['request_duration'][$key] = $d;
        return $m;
    });
}

/**
 * Render metrics in Prometheus format
 */
function renderMetrics(): string {
    $metrics = readMetrics();
    $output = [];

    // Request counter
    $output[] = "# HELP http_requests_total Total number of HTTP requests";
    $output[] = "# TYPE http_requests_total counter";
    foreach ($metrics['requests_total'] as $key => $count) {
        [$method, $path, $status] = explode('|', $key);
        $output[] = "http_requests_total{method=\"{$method}\",path=\"{$path}\",status=\"{$status}\"} {$count}";
    }

    // Request duration (summary without quantiles)
    $output[] = "";
    $output[] = "# HELP http_request_duration_seconds Duration of HTTP requests";
    $output[] = "# TYPE http_request_duration_seconds summary";
    foreach ($metrics['request_duration'] as $key => $data) {
        [$method, $path, $status] = explode('|', $key);
        $labels = "method=\"{$method}\",path=\"{$path}\",status=\"{$status}\"";
        $output[] = "http_request_duration_seconds_sum{{$labels}} {$data['sum']}";
        $output[] = "http_request_duration_seconds_count{{$labels}} {$data['count']}";
    }

    // Basic PHP info
    $output[] = "";
    $output[] = "# HELP php_info PHP version info";
    $output[] = "# TYPE php_info gauge";
    $output[] = "php_info{version=\"" . PHP_VERSION . "\"} 1";

    return implode("\n", $output) . "\n";
}
