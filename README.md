# axiom-otel

Install [OpenTelemetry Collector Contrib](https://github.com/open-telemetry/opentelemetry-collector-releases) on a Linux VM or VPS and ship **host journald logs** to a self-hosted [OpenObserve](https://openobserve.ai) over OTLP/HTTP.

The installer collects **logs only**. Host metrics (CPU, memory, disk) are expected to come from a separate host monitor such as Beszel, so no metrics pipeline is configured.

The installer is idempotent: it is safe to run on a new machine or an existing one. A later run detects an existing `otelcol-contrib` install, upgrades the package when a newer release is requested, rewrites the collector config and env file, and restarts the service.

Debian/Ubuntu is the primary target. RHEL-family systems are supported via the official RPM. Other systemd hosts fall back to the official tarball.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/imp-coders/axiom-otel/main/install.sh | sudo env O2_ENDPOINT=... O2_USER=... O2_TOKEN=... bash
```

Replace the placeholders: `O2_ENDPOINT` is the OpenObserve base URL (for example `https://openobserve.example.com`), `O2_USER` is an OpenObserve user email, and `O2_TOKEN` is that user's password or, preferably, an **ingestion token** (OpenObserve UI: *Data sources → Ingestion*).

`O2_ENDPOINT`, `O2_USER` and `O2_TOKEN` are required on the first run. They are stored in `/etc/otelcol-contrib/openobserve.env` (mode `600`) and are never written into the collector config or printed. Later runs can omit them if that file already exists.

Optional environment variables:

| Variable | Default | Notes |
| --- | --- | --- |
| `O2_ENDPOINT` | (required on first run) | OpenObserve base URL, no path. A trailing `/` or `/api/<org>` is stripped. |
| `O2_USER` | (required on first run) | OpenObserve user email |
| `O2_TOKEN` | (required on first run) | Password or ingestion token |
| `O2_ORG` | `default` | OpenObserve organization |
| `O2_STREAM` | `hosts_logs` | Target logs stream. OpenObserve only allows letters, digits, `_` and `:` in stream names; a `-` is converted to `_`. The stream is created on first ingest. |
| `JOURNALD_PRIORITY` | `warning` | Least severe journald priority to ship: `emerg alert crit err warning notice info debug` |
| `OTELCOL_VERSION` | latest official release | Pin with a semver such as `v0.167.0` |

Example with a custom stream and only errors:

```bash
curl -fsSL https://raw.githubusercontent.com/imp-coders/axiom-otel/main/install.sh \
  | sudo env O2_ENDPOINT=https://openobserve.example.com O2_USER=user@example.com O2_TOKEN=YOUR_TOKEN O2_STREAM=hosts_logs JOURNALD_PRIORITY=err bash
```

## How data is sent

The collector's `otlp_http` exporter posts to:

- `POST <O2_ENDPOINT>/api/<O2_ORG>/v1/logs`
- `Authorization: Basic base64(<O2_USER>:<O2_TOKEN>)` (added by the `basic_auth` extension)
- `stream-name: <O2_STREAM>`

See [OTLP log ingestion](https://openobserve.ai/docs/ingestion/logs/otlp/) and the [OTLP logs API reference](https://openobserve.ai/docs/reference/api/ingestion/logs/otlp/).

## What the collector ships (disk-friendly defaults)

- **journald** entries at priority `warning` and more severe, starting at `end` (no historical backfill), with a file-storage cursor so restarts do not reship.
- **Container logs are dropped**, because application/container logs are collected elsewhere:
  - records with `CONTAINER_ID`, `CONTAINER_ID_FULL`, `CONTAINER_NAME` or `CONTAINER_TAG` (Docker/Podman journald log driver, Kubernetes CRI);
  - records from container scope units `docker-<id>.scope` or `libpod-<id>.scope`.

  Logs from the `docker.service` and `containerd.service` daemons themselves are host logs and are kept.
- **Noisy journald fields removed**: `__*` bookkeeping fields (`__CURSOR`, `__MONOTONIC_TIMESTAMP`, `__SEQNUM`...), `_BOOT_ID`, `_MACHINE_ID`, `_CAP_EFFECTIVE`, `_SYSTEMD_INVOCATION_ID`, cgroup/slice, audit and similar fields.
- `memory_limiter` (128 MiB) and `batch` processors.
- `host.name` from the OS hostname (`resource_detection`, `system` detector).
- The sending queue is in memory only; nothing is buffered to disk on the host.

The default collector listeners (OTLP, pprof, zpages) are **not** enabled. The service runs as the `otelcol-contrib` user, which is added to the `systemd-journal` group (or `adm` if that group does not exist).

After install, check the service with:

```bash
systemctl status otelcol-contrib
journalctl -u otelcol-contrib -f
```

## Retention

By default OpenObserve keeps data for a very long time: `ZO_COMPACT_DATA_RETENTION_DAYS` defaults to `3650` (10 years, minimum 3). Without a retention setting, host logs would accumulate on the OpenObserve disk indefinitely.

Recommended: keep the hosts stream for **14 days**. Either

- set per-stream retention: **Streams → `hosts_logs` → Stream details → Configuration → Data Retention (days) = 14** (the stream appears after the first logs arrive), or
- set the global `ZO_COMPACT_DATA_RETENTION_DAYS=14` on the OpenObserve server. This applies to **all** streams that have no per-stream retention, so prefer the per-stream setting if other streams need longer retention.

See the [environment variables reference](https://openobserve.ai/docs/administration/configuration/environment-variables/) and [stream details](https://openobserve.ai/docs/user-guide/data-processing/streams/stream-details/).

## Migration from the Axiom version

Previous versions of this installer shipped host metrics and journald to Axiom. When this version runs on such a host:

- `/etc/otelcol-contrib/axiom.env` is **left in place but no longer used**. It contains the old Axiom token; delete it manually if you no longer need it.
- the old systemd drop-in `/etc/systemd/system/otelcol-contrib.service.d/10-axiom.conf` (which loaded `axiom.env`) is removed;
- `config.yaml` is replaced with the logs-only OpenObserve config, and the metrics pipeline is removed.

## Files written on the host

| Path | Purpose |
| --- | --- |
| `/etc/otelcol-contrib/config.yaml` | Collector config (no credentials) |
| `/etc/otelcol-contrib/openobserve.env` | Endpoint, org, user, token, stream, priority (mode `600`) |
| `/etc/systemd/system/otelcol-contrib.service.d/10-openobserve.conf` | systemd `EnvironmentFile` drop-in |
| `/var/lib/otelcol-contrib/file_storage` | journald cursor |
| `/etc/otelcol-contrib/axiom.env` | Legacy Axiom settings, if present; unused |
