# Telemetry Stack

OpenTelemetry ingestion with Grafana Alloy, and trace storage in Tempo. OTLP traces go to Tempo, OTLP metrics to Prometheus and OTLP logs to Loki.

## Components

| Service | Port | Description |
|---------|------|-------------|
| **Tempo** | 3200 (localhost) | Trace storage and querying |
| **Tempo gRPC** | 9095 (localhost) | Tempo's internal gRPC API; not an OTLP port, do not send traces here |
| **Alloy** | 12346 (localhost) | OTLP receiver; routes traces, metrics and logs (UI at `/`) |

Containers: `oib-tempo`, `oib-alloy-telemetry`. Volume: `oib-tempo-data`. `oib-tempo` loads the whole root `.env` (`env_file`), so its values, including `GRAFANA_ADMIN_PASSWORD`, are visible through `docker inspect oib-tempo`.

**OTLP ingestion ports** (`OTEL_BIND_ADDR`, default `127.0.0.1`), served by `oib-alloy-telemetry`:

| Protocol | Port | Description |
|----------|------|-------------|
| OTLP gRPC | 4317 | Traces, metrics and logs |
| OTLP HTTP | 4318 | `/v1/traces`, `/v1/metrics`, `/v1/logs` |

| Signal | Stored in | How |
|--------|-----------|-----|
| Traces | Tempo | OTLP gRPC to `oib-tempo:4317` |
| Metrics | Prometheus | Prometheus's OTLP receiver (`/api/v1/otlp`); `service.name` becomes the `job` label, other resource attributes go to `target_info` |
| Logs | Loki | Loki's OTLP endpoint (`/otlp`); `service_name` and a few other resource attributes become labels, `trace_id`/`span_id` structured metadata |

Each exporter queues in memory and retries for up to 10 minutes while its backend is down; a restart of this Alloy loses the queue.

### Guarding against floods and high cardinality

- **Memory limiter.** When the pipeline reaches 75% of the container's 512 MB, Alloy refuses new data with a retryable error (SDKs back off and retry) instead of running out of memory.
- **Few labels from OTLP metrics.** Prometheus turns only `service.name` and `service.instance.id` into labels (`job`, `instance`); other resource attributes go to the single `target_info` series. Data-point attributes do become labels, which is where cardinality comes from.
- **`PrometheusSeriesSurge` alert.** Fires when the in-memory series count grows by half (and by at least 20,000) within an hour. Find the metric responsible at `http://localhost:9090/tsdb-status` (highest series count by metric name and label).
- **Dropping a noisy attribute.** Fix it in the app if you can. Otherwise, delete it in `config/alloy-config.alloy` before it reaches Prometheus, with an `otelcol.processor.attributes` between the batch processor and the Prometheus exporter (an example is in the file's comments), then `make restart-telemetry`.
- **Loki** has its own limits: OTLP logs index only a fixed set of resource attributes as labels (`service_name` and a few others), the rest are unindexed metadata, and a tenant can have at most 10,000 active streams.

### Exposing OTLP to other hosts

Set `OTEL_BIND_ADDR=0.0.0.0` only when applications on other hosts need to send data. Anyone who can reach the ports can then write traces, metrics and logs, so:

1. **Set a token.** Put `OTEL_AUTH_TOKEN=<random>` in `.env` (`openssl rand -hex 32`), then `make update-telemetry`. The host ports then require `Authorization: Bearer <token>` and answer 401 (HTTP) or `Unauthenticated` (gRPC) without it. In OpenTelemetry SDKs: `OTEL_EXPORTER_OTLP_HEADERS=Authorization=Bearer%20<token>`. `make install`, `make update` and `make update-telemetry` warn when the ports are exposed without a token.
2. **Firewall the ports** to the hosts that send data (see [production hardening](../docs/production-hardening.md#firewall-rules)).
3. **Use TLS** through a reverse proxy if the network isn't trusted: the token is sent in clear text otherwise.

Containers on `oib-network` reach a separate receiver (`oib-alloy-telemetry:4317`/`4318`) that needs no token, so `make update` with a new token doesn't break them. The token only guards the published host ports.

## Features

- **OpenTelemetry native**: Accepts OTLP traces, metrics and logs (gRPC and HTTP)
- **TraceQL**: Query traces using Grafana's TraceQL language
- **Local storage**: Blocks and WAL on the `oib-tempo-data` volume (`backend: local`)
- **Trace-to-logs and trace-to-profiles**: Links from a span to Loki and Pyroscope in Grafana (see [Linking traces and logs](../README.md#linking-traces-and-logs))

## What it adds

- **Default span attributes.** Alloy adds `environment="homelab"` and `collector="alloy"` to spans that don't have them (`otelcol.processor.attributes` in `config/alloy-config.alloy`); values your app sets are kept.
- **Service graph and span metrics.** Tempo's metrics generator writes `traces_service_graph_*` and `traces_spanmetrics_*` series to Prometheus (remote write), which feeds the Service Graph view in Explore → Tempo.

## Quick Start

```bash
# Install from repo root
make install-telemetry

# Check status
make status

# View logs
make logs-telemetry
```

## Configuration

### Tempo Configuration
Edit `config/tempo.yaml`:
- `backend_scheduler.provider.compaction.compaction.block_retention` and `backend_worker.compaction.block_retention`: How long to keep traces (default: 72h = 3 days). Tempo 3 has no `compactor` block; set both to the same value.

Retention is set only in this file; there is no environment variable for it. Apply changes with `make restart-telemetry`.

### Alloy Configuration
Edit `config/alloy-config.alloy`:
- OTLP receiver settings
- Batch processing configuration (1s timeout, 1024 spans)
- Span attributes added to every span
- Tempo exporter endpoint (`oib-tempo:4317`, plaintext)
- An optional, commented-out debug exporter that logs received traces

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `TEMPO_HTTP_PORT` | `3200` | Tempo HTTP API port |
| `TEMPO_GRPC_PORT` | `9095` | Tempo gRPC port |
| `OTEL_BIND_ADDR` | `127.0.0.1` | OTLP receiver bind address |
| `OTEL_GRPC_PORT` | `4317` | OTLP gRPC receiver port |
| `OTEL_HTTP_PORT` | `4318` | OTLP HTTP receiver port |
| `OTEL_AUTH_TOKEN` | (unset) | Bearer token required on the host OTLP ports when set |
| `ALLOY_TELEMETRY_PORT` | `12346` | Alloy UI port |
| `TEMPO_VERSION` | `3.1.1` | Tempo image tag |
| `ALLOY_VERSION` | `v1.22.0` | Alloy image tag |

## Sending Traces

### Python (OpenTelemetry)
```python
from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor

# Setup
provider = TracerProvider()
exporter = OTLPSpanExporter(endpoint="localhost:4317", insecure=True)
provider.add_span_processor(BatchSpanProcessor(exporter))
trace.set_tracer_provider(provider)

# Create spans
tracer = trace.get_tracer(__name__)
with tracer.start_as_current_span("my-operation"):
    # Your code here
    pass
```

### Node.js (OpenTelemetry)
```javascript
const { NodeSDK } = require('@opentelemetry/sdk-node');
const { OTLPTraceExporter } = require('@opentelemetry/exporter-trace-otlp-grpc');

const sdk = new NodeSDK({
  traceExporter: new OTLPTraceExporter({
    url: 'http://localhost:4317',
  }),
});
sdk.start();
```

### Environment Variable Configuration
Most OpenTelemetry SDKs support auto-configuration:
```bash
export OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318
export OTEL_SERVICE_NAME=my-service
```

### Docker Compose Integration
Recommended: join `oib-network` and use the container name.
```yaml
services:
  my-app:
    networks:
      - oib-network
    environment:
      - OTEL_EXPORTER_OTLP_ENDPOINT=http://oib-alloy-telemetry:4318
      - OTEL_SERVICE_NAME=my-app

networks:
  oib-network:
    external: true
```

Without `oib-network`, go through the host:
```yaml
services:
  my-app:
    extra_hosts:
      - "host.docker.internal:host-gateway"   # needed on Linux
    environment:
      - OTEL_EXPORTER_OTLP_ENDPOINT=http://host.docker.internal:4318
      - OTEL_SERVICE_NAME=my-app
```

On Linux this only works with `OTEL_BIND_ADDR=0.0.0.0`: with the default `127.0.0.1`, the OTLP ports are not reachable through the Docker bridge gateway. This path goes through the host ports, so it needs the token when `OTEL_AUTH_TOKEN` is set; `oib-alloy-telemetry:4318` on `oib-network` doesn't.

## Troubleshooting

```bash
# Check if Tempo is ready
curl http://localhost:3200/ready

# Check Alloy pipeline status
open http://localhost:12346

# Verify OTLP endpoint is accessible
curl -v http://localhost:4318/v1/traces

# View Tempo and Alloy logs
make logs-telemetry

# Show the endpoints to configure in your app
make info-telemetry
```

The Tempo image is distroless, so the container has no Docker healthcheck. `make health` and the Blackbox probe on `http://oib-tempo:3200/ready` report its readiness instead.

## Backup and Restore

```bash
make backup-tempo                          # writes ./backups/tempo_<YYYYMMDD_HHMMSS>.tar.gz
make restore-tempo FILE=./backups/tempo_YYYYMMDD_HHMMSS.tar.gz
```

Restore asks for confirmation, stops Tempo, replaces the contents of `oib-tempo-data`, and starts Tempo again. `make uninstall-telemetry` deletes the volume.

## Querying Traces

In Grafana, use the Tempo datasource with TraceQL:

```
# Find traces by service
{ resource.service.name = "my-app" }

# Find slow traces
{ duration > 1s }

# Find errors
{ status = error }
```
