# axiom-otel

Install [OpenTelemetry Collector Contrib](https://github.com/open-telemetry/opentelemetry-collector-releases) on a Linux VM or VPS and ship **host metrics** plus **journald logs** to [Axiom](https://axiom.co) over OTLP/HTTP.

The installer is idempotent: it is safe to run on a new machine or an existing one. A later run detects an existing `otelcol-contrib` install, upgrades the package when a newer release is requested, rewrites the Axiom config and env file, and restarts the service.

Debian/Ubuntu is the primary target. RHEL-family systems are supported via the official RPM. Other systemd hosts fall back to the official tarball.

## Install

Create the Axiom datasets first (see below), then:

```bash
curl -fsSL https://raw.githubusercontent.com/imp-coders/axiom-otel/main/install.sh \
  | sudo env AXIOM_TOKEN=YOUR_TOKEN bash
```

`AXIOM_TOKEN` is required on the first run. It is stored in `/etc/otelcol-contrib/axiom.env` (mode `600`) and is never written into the collector config. Later runs can omit the token if that file already exists.

Optional environment variables:

| Variable | Default | Notes |
| --- | --- | --- |
| `AXIOM_TOKEN` | (required on first run) | Axiom API token with ingest permission for the two datasets |
| `AXIOM_DOMAIN` | `us-east-1.aws.edge.axiom.co` | Ingest edge domain. EU: `eu-central-1.aws.edge.axiom.co`. Do **not** use `api.axiom.co` for OTLP ingest. |
| `AXIOM_LOGS_DATASET` | `hosts-logs` | Events dataset |
| `AXIOM_METRICS_DATASET` | `hosts-metrics` | Metrics dataset |
| `OTELCOL_VERSION` | latest official release | Pin with a semver such as `v0.166.0` |

Example with a pinned collector version and the EU edge:

```bash
curl -fsSL https://raw.githubusercontent.com/imp-coders/axiom-otel/main/install.sh \
  | sudo env AXIOM_TOKEN=YOUR_TOKEN AXIOM_DOMAIN=eu-central-1.aws.edge.axiom.co OTELCOL_VERSION=v0.166.0 bash
```

## Dataset prerequisites

Create these two datasets in Axiom before the first scrape (or change the names with the variables above):

- `hosts-logs` — dataset type **Events**
- `hosts-metrics` — dataset type **Metrics** (kind `otel:metrics:v1`)

Logs and metrics cannot share a dataset. The collector sends them with different headers:

- logs: `authorization: Bearer <token>` and `x-axiom-dataset: <logs dataset>`
- metrics: `authorization: Bearer <token>` and `x-axiom-metrics-dataset: <metrics dataset>`

See [Send OpenTelemetry data to Axiom](https://axiom.co/docs/send-data/opentelemetry) and [Edge deployments](https://axiom.co/docs/reference/edge-deployments).

## What the collector ships

- **Metrics** every 30s from the `hostmetrics` receiver: CPU, memory, disk, filesystem, network, load
- **Logs** from journald at priority `info` and above, starting at `end` (no historical backfill), with a file-storage cursor so restarts do not reship
- Resource attributes from the `system` detector (`host.name` from the OS hostname)

The default collector listeners (OTLP, pprof, zpages, debug exporter) are **not** enabled. The service runs as the `otelcol-contrib` user, which is added to the `systemd-journal` group (or `adm` if that group does not exist).

After install, check the service with:

```bash
systemctl status otelcol-contrib
journalctl -u otelcol-contrib -f
```

## Coolify / application logs

On hosts that already ship application logs to Axiom through Coolify (or another container platform), journald may also capture container output. That can overlap with an existing app-logs dataset. This installer is meant for **host** telemetry (machine metrics and the systemd journal). If the duplication is noisy, tighten the journald `priority`, or filter units in `/etc/otelcol-contrib/config.yaml` (the file is rewritten on each installer run, so keep local edits somewhere you can re-apply, or open a PR).

## Files written on the host

| Path | Purpose |
| --- | --- |
| `/etc/otelcol-contrib/config.yaml` | Collector config (no token) |
| `/etc/otelcol-contrib/axiom.env` | Token, domain, and dataset names (mode `600`) |
| `/etc/systemd/system/otelcol-contrib.service.d/10-axiom.conf` | systemd `EnvironmentFile` drop-in |
| `/var/lib/otelcol-contrib/file_storage` | journald cursor |
