#!/usr/bin/env bash
#
# Install or upgrade OpenTelemetry Collector Contrib on a Linux VM/VPS and
# ship host metrics plus journald logs to Axiom over OTLP/HTTP.
#
# Safe to rerun: existing otelcol-contrib installs are detected, the package
# is upgraded when a newer release is requested, and the Axiom config, env
# file, and systemd unit drop-in are rewritten before the service restarts.
#
# New or existing machine (idempotent; safe to rerun):
#   curl -fsSL https://raw.githubusercontent.com/imp-coders/axiom-otel/main/install.sh \
#     | sudo env AXIOM_TOKEN=YOUR_TOKEN bash
#
# On later runs you can omit AXIOM_TOKEN if /etc/otelcol-contrib/axiom.env already exists.
#
# Required on first run:
#   AXIOM_TOKEN              Axiom API token with ingest permission
#                            (never commit this; stored in /etc/otelcol-contrib/axiom.env)
#
# Optional:
#   AXIOM_DOMAIN             Ingest edge domain
#                            default: us-east-1.aws.edge.axiom.co
#                            EU:      eu-central-1.aws.edge.axiom.co
#   AXIOM_LOGS_DATASET       default: hosts-logs      (Axiom Events dataset)
#   AXIOM_METRICS_DATASET    default: hosts-metrics   (Axiom Metrics dataset)
#   OTELCOL_VERSION          default: latest  (for example v0.166.0)
#
# Create the two datasets in Axiom before the first scrape:
#   hosts-logs     — dataset type Events
#   hosts-metrics  — dataset type Metrics
#
# Official docs: https://axiom.co/docs/send-data/opentelemetry
#                https://axiom.co/docs/reference/edge-deployments

set -euo pipefail
umask 077

CONF_DIR=/etc/otelcol-contrib
ENV_FILE=${CONF_DIR}/axiom.env
CONFIG_FILE=${CONF_DIR}/config.yaml
DROPIN_DIR=/etc/systemd/system/otelcol-contrib.service.d
DROPIN_FILE=${DROPIN_DIR}/10-axiom.conf
STORAGE_DIR=/var/lib/otelcol-contrib/file_storage
SERVICE_NAME=otelcol-contrib
SERVICE_USER=otelcol-contrib
RELEASES_API=https://api.github.com/repos/open-telemetry/opentelemetry-collector-releases/releases
RELEASES_DOWNLOAD=https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download
DEFAULT_DOMAIN=us-east-1.aws.edge.axiom.co
DEFAULT_LOGS_DATASET=hosts-logs
DEFAULT_METRICS_DATASET=hosts-metrics
USER_AGENT=axiom-otel.sh

log() {
  printf '\n==> %s\n' "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

atomic_install() {
  local source_file=$1
  local target_file=$2
  local mode=$3
  local owner=$4
  local group=$5
  local target_dir temp_file

  target_dir=$(dirname -- "$target_file")
  mkdir -p -- "$target_dir"
  temp_file=$(mktemp "${target_dir}/.$(basename -- "$target_file").tmp.XXXXXX")
  install -m "$mode" -o "$owner" -g "$group" -- "$source_file" "$temp_file"
  mv -fT -- "$temp_file" "$target_file"
}

# Read KEY from a systemd EnvironmentFile without sourcing it.
envfile_get() {
  local key=$1
  local file=$2
  local line value

  [[ -r $file ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    case $line in
      "${key}="*)
        value=${line#*=}
        value=${value#\"}
        value=${value%\"}
        printf '%s' "$value"
        return 0
        ;;
    esac
  done < "$file"
}

require_token() {
  [[ -n $AXIOM_TOKEN ]] || \
    die "AXIOM_TOKEN is required on first run (ingest API token). On later runs it can be omitted if ${ENV_FILE} already exists."
  [[ $AXIOM_TOKEN != *$'\n'* && $AXIOM_TOKEN != *$'\r'* ]] || \
    die "AXIOM_TOKEN must be a single line."
  [[ $AXIOM_TOKEN != *[[:space:]]* ]] || \
    die "AXIOM_TOKEN must not contain whitespace."
}

require_name() {
  local label=$1
  local value=$2
  [[ $value =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,126}$ ]] || \
    die "${label} has an invalid value: ${value}"
}

normalize_domain() {
  local domain=$1
  domain=${domain#https://}
  domain=${domain#http://}
  domain=${domain%/}
  printf '%s' "$domain"
}

detect_arch() {
  case $(uname -m) in
    x86_64|amd64)  printf 'amd64' ;;
    aarch64|arm64) printf 'arm64' ;;
    *) die "Unsupported architecture: $(uname -m). This script supports linux amd64 and arm64." ;;
  esac
}

detect_pkg_format() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
  fi
  local hint
  hint="${ID:-} ${ID_LIKE:-}"
  case $hint in
    *debian*|*ubuntu*)
      command -v dpkg >/dev/null 2>&1 || die "dpkg is required on Debian/Ubuntu."
      printf 'deb'
      ;;
    *rhel*|*centos*|*fedora*|*rocky*|*almalinux*|*amzn*|*sles*|*suse*)
      command -v rpm >/dev/null 2>&1 || die "rpm is required on RHEL-family systems."
      printf 'rpm'
      ;;
    *)
      if command -v dpkg >/dev/null 2>&1; then
        printf 'deb'
      elif command -v rpm >/dev/null 2>&1; then
        printf 'rpm'
      else
        printf 'tar'
      fi
      ;;
  esac
}

installed_version() {
  if command -v dpkg-query >/dev/null 2>&1 && dpkg-query -W -f '${Status}' "$SERVICE_NAME" 2>/dev/null | grep -q 'install ok installed'; then
    dpkg-query -W -f '${Version}' "$SERVICE_NAME" | sed -E 's/[-+].*$//'
    return 0
  fi
  if command -v rpm >/dev/null 2>&1 && rpm -q "$SERVICE_NAME" >/dev/null 2>&1; then
    rpm -q --qf '%{VERSION}' "$SERVICE_NAME"
    return 0
  fi
  if command -v otelcol-contrib >/dev/null 2>&1; then
    otelcol-contrib --version 2>/dev/null | sed -nE 's/.*([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n1
    return 0
  fi
  return 1
}

resolve_version() {
  local requested=${1:-latest} tag

  if [[ $requested != latest ]]; then
    requested=${requested#v}
    [[ $requested =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || \
      die "OTELCOL_VERSION must be 'latest' or a semver like v0.166.0 (got: $1)"
    printf '%s' "$requested"
    return 0
  fi

  tag=$(curl -fsSL -A "$USER_AGENT" -H 'Accept: application/vnd.github+json' \
    "${RELEASES_API}/latest" | sed -nE 's/.*"tag_name":[[:space:]]*"v?([^"]+)".*/\1/p' | head -n1)
  if [[ -z $tag ]]; then
    tag=$(curl -fsSLI -A "$USER_AGENT" -o /dev/null -w '%{url_effective}' \
      "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/latest")
    tag=${tag##*/}
    tag=${tag#v}
  fi
  [[ $tag =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Could not resolve the latest otelcol-contrib version."
  printf '%s' "$tag"
}

download_verified() {
  local url=$1
  local dest=$2
  local sha_url=${url}.sha256
  local sha_file=${dest}.sha256
  local expected

  curl -fL --retry 3 -A "$USER_AGENT" -o "$dest" -- "$url"
  curl -fL --retry 3 -A "$USER_AGENT" -o "$sha_file" -- "$sha_url"
  expected=$(awk 'NF { print $1; exit }' "$sha_file")
  [[ $expected =~ ^[a-fA-F0-9]{64}$ ]] || die "Checksum file from ${sha_url} is not a SHA-256 digest."
  printf '%s  %s\n' "$expected" "$dest" | sha256sum -c -
}

install_deb() {
  local pkg=$1
  dpkg -i -- "$pkg" || apt-get -y -f install
}

install_rpm() {
  local pkg=$1
  if command -v dnf >/dev/null 2>&1; then
    dnf -y install "$pkg"
  elif command -v yum >/dev/null 2>&1; then
    yum -y localinstall "$pkg"
  else
    rpm -Uvh -- "$pkg"
  fi
}

install_tarball() {
  local archive=$1
  local extract=$2

  mkdir -p -- "$extract"
  tar -xzf "$archive" -C "$extract"
  local binary
  binary=$(find "$extract" -type f -name otelcol-contrib -perm -u+x | head -n1)
  [[ -n $binary ]] || die "otelcol-contrib binary not found in the release tarball."

  getent passwd "$SERVICE_USER" >/dev/null || \
    useradd --system --user-group --no-create-home --shell /sbin/nologin "$SERVICE_USER"

  install -m 0755 -o root -g root -- "$binary" /usr/bin/otelcol-contrib
  mkdir -p -- "$CONF_DIR"

  if [[ ! -e ${CONF_DIR}/otelcol-contrib.conf ]]; then
    cat > "$tmp_unit_dir/otelcol-contrib.conf" <<'EOF'
# Systemd environment file for the otelcol-contrib service
OTELCOL_OPTIONS="--config=/etc/otelcol-contrib/config.yaml"
EOF
    atomic_install "$tmp_unit_dir/otelcol-contrib.conf" "${CONF_DIR}/otelcol-contrib.conf" 0644 root root
  fi

  cat > "$tmp_unit_dir/otelcol-contrib.service" <<'EOF'
[Unit]
Description=OpenTelemetry Collector Contrib
After=network.target

[Service]
EnvironmentFile=/etc/otelcol-contrib/otelcol-contrib.conf
ExecStart=/usr/bin/otelcol-contrib $OTELCOL_OPTIONS
ExecReload=/bin/kill -HUP $MAINPID
KillMode=mixed
Restart=on-failure
Type=simple
User=otelcol-contrib
Group=otelcol-contrib

NoNewPrivileges=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true
ProtectControlGroups=true
ProtectKernelModules=true
ProtectKernelTunables=true
ProtectHostname=true

[Install]
WantedBy=multi-user.target
EOF
  atomic_install "$tmp_unit_dir/otelcol-contrib.service" /lib/systemd/system/otelcol-contrib.service 0644 root root
}

write_env_file() {
  local tmp=$1/axiom.env
  {
    printf '%s\n' '# Managed by axiom-otel.sh. Do not put this file in version control.'
    printf 'AXIOM_TOKEN=%s\n' "$AXIOM_TOKEN"
    printf 'AXIOM_DOMAIN=%s\n' "$AXIOM_DOMAIN"
    printf 'AXIOM_LOGS_DATASET=%s\n' "$AXIOM_LOGS_DATASET"
    printf 'AXIOM_METRICS_DATASET=%s\n' "$AXIOM_METRICS_DATASET"
  } > "$tmp"
  atomic_install "$tmp" "$ENV_FILE" 0600 root root
}

write_config() {
  local tmp=$1/config.yaml
  cat > "$tmp" <<'EOF'
# Managed by axiom-otel.sh.
# Logs use x-axiom-dataset; metrics use x-axiom-metrics-dataset.
# Endpoint is the Axiom edge base domain (the exporter appends /v1/logs or /v1/metrics).

extensions:
  file_storage/journald:
    directory: /var/lib/otelcol-contrib/file_storage
    create_directory: true

receivers:
  hostmetrics:
    collection_interval: 30s
    scrapers:
      cpu: {}
      memory: {}
      disk: {}
      filesystem: {}
      network: {}
      load: {}
  journald:
    start_at: end
    priority: info
    storage: file_storage/journald

processors:
  resourcedetection:
    detectors: [system]
    override: false
    system:
      hostname_sources: [os]
  batch:
    send_batch_max_size: 8192

exporters:
  otlphttp/logs:
    compression: zstd
    endpoint: https://${env:AXIOM_DOMAIN}
    headers:
      authorization: "Bearer ${env:AXIOM_TOKEN}"
      x-axiom-dataset: ${env:AXIOM_LOGS_DATASET}
  otlphttp/metrics:
    compression: zstd
    endpoint: https://${env:AXIOM_DOMAIN}
    headers:
      authorization: "Bearer ${env:AXIOM_TOKEN}"
      x-axiom-metrics-dataset: ${env:AXIOM_METRICS_DATASET}

service:
  extensions: [file_storage/journald]
  pipelines:
    logs:
      receivers: [journald]
      processors: [resourcedetection, batch]
      exporters: [otlphttp/logs]
    metrics:
      receivers: [hostmetrics]
      processors: [resourcedetection, batch]
      exporters: [otlphttp/metrics]
EOF
  atomic_install "$tmp" "$CONFIG_FILE" 0640 root "$SERVICE_USER"
}

write_dropin() {
  local tmp=$1/10-axiom.conf
  mkdir -p -- "$DROPIN_DIR"
  cat > "$tmp" <<EOF
[Service]
EnvironmentFile=${ENV_FILE}
EOF
  atomic_install "$tmp" "$DROPIN_FILE" 0644 root root
}

ensure_journal_access() {
  command -v journalctl >/dev/null 2>&1 || \
    die "journalctl is required (the journald receiver shells out to it)."

  if getent group systemd-journal >/dev/null; then
    usermod -aG systemd-journal "$SERVICE_USER"
  elif getent group adm >/dev/null; then
    usermod -aG adm "$SERVICE_USER"
  else
    die "Cannot grant journal access: neither systemd-journal nor adm group exists."
  fi
}

ensure_storage_dir() {
  mkdir -p -- "$STORAGE_DIR"
  chown -R "${SERVICE_USER}:${SERVICE_USER}" /var/lib/otelcol-contrib
  chmod 0750 /var/lib/otelcol-contrib "$STORAGE_DIR"
}

validate_config() {
  log "Validating collector config"
  # EnvironmentFile values are not visible here; export the same ones for validate.
  AXIOM_TOKEN=$AXIOM_TOKEN \
  AXIOM_DOMAIN=$AXIOM_DOMAIN \
  AXIOM_LOGS_DATASET=$AXIOM_LOGS_DATASET \
  AXIOM_METRICS_DATASET=$AXIOM_METRICS_DATASET \
    otelcol-contrib validate --config="$CONFIG_FILE"
}

# --- main ---

[[ ${EUID} -eq 0 ]] || die "Run this script as root (for example with sudo env AXIOM_TOKEN=... bash)."
command -v curl >/dev/null 2>&1 || die "curl is required."
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required."
command -v systemctl >/dev/null 2>&1 || die "systemd (systemctl) is required."
command -v tar >/dev/null 2>&1 || die "tar is required."

WORKDIR=$(mktemp -d)
tmp_unit_dir=$WORKDIR
cleanup() { rm -rf -- "$WORKDIR"; }
trap cleanup EXIT

if [[ -r $ENV_FILE ]]; then
  AXIOM_TOKEN=${AXIOM_TOKEN:-$(envfile_get AXIOM_TOKEN "$ENV_FILE")}
  AXIOM_DOMAIN=${AXIOM_DOMAIN:-$(envfile_get AXIOM_DOMAIN "$ENV_FILE")}
  AXIOM_LOGS_DATASET=${AXIOM_LOGS_DATASET:-$(envfile_get AXIOM_LOGS_DATASET "$ENV_FILE")}
  AXIOM_METRICS_DATASET=${AXIOM_METRICS_DATASET:-$(envfile_get AXIOM_METRICS_DATASET "$ENV_FILE")}
fi

require_token
AXIOM_DOMAIN=$(normalize_domain "${AXIOM_DOMAIN:-$DEFAULT_DOMAIN}")
AXIOM_LOGS_DATASET=${AXIOM_LOGS_DATASET:-$DEFAULT_LOGS_DATASET}
AXIOM_METRICS_DATASET=${AXIOM_METRICS_DATASET:-$DEFAULT_METRICS_DATASET}
require_name AXIOM_DOMAIN "$AXIOM_DOMAIN"
require_name AXIOM_LOGS_DATASET "$AXIOM_LOGS_DATASET"
require_name AXIOM_METRICS_DATASET "$AXIOM_METRICS_DATASET"
[[ $AXIOM_DOMAIN == *.* ]] || die "AXIOM_DOMAIN should be a hostname such as ${DEFAULT_DOMAIN}."

ARCH=$(detect_arch)
PKG_FORMAT=$(detect_pkg_format)
TARGET_VERSION=$(resolve_version "${OTELCOL_VERSION:-latest}")
CURRENT_VERSION=$(installed_version || true)
ASSET_VERSION=${TARGET_VERSION}

log "Architecture: linux/${ARCH}"
log "Package format: ${PKG_FORMAT}"
log "Requested otelcol-contrib ${TARGET_VERSION}"
if [[ -n $CURRENT_VERSION ]]; then
  log "Installed otelcol-contrib ${CURRENT_VERSION}"
else
  log "No existing otelcol-contrib install detected"
fi

need_install=yes
if [[ -n $CURRENT_VERSION && $CURRENT_VERSION == "$TARGET_VERSION" ]]; then
  need_install=no
  log "Package already at ${TARGET_VERSION}; refreshing config only"
fi

# If an older version is installed, or nothing is installed, fetch and install.
if [[ $need_install == yes ]]; then
  case $PKG_FORMAT in
    deb|rpm)
      asset="otelcol-contrib_${ASSET_VERSION}_linux_${ARCH}.${PKG_FORMAT}"
      pkg_path="${WORKDIR}/${asset}"
      log "Downloading ${asset}"
      download_verified "${RELEASES_DOWNLOAD}/v${ASSET_VERSION}/${asset}" "$pkg_path"
      log "Installing ${asset}"
      if [[ $PKG_FORMAT == deb ]]; then
        export DEBIAN_FRONTEND=noninteractive
        install_deb "$pkg_path"
      else
        install_rpm "$pkg_path"
      fi
      ;;
    tar)
      asset="otelcol-contrib_${ASSET_VERSION}_linux_${ARCH}.tar.gz"
      pkg_path="${WORKDIR}/${asset}"
      log "No deb/rpm package manager detected; falling back to the official tarball"
      download_verified "${RELEASES_DOWNLOAD}/v${ASSET_VERSION}/${asset}" "$pkg_path"
      install_tarball "$pkg_path" "${WORKDIR}/extract"
      ;;
  esac
  command -v otelcol-contrib >/dev/null 2>&1 || die "otelcol-contrib was not found on PATH after installation."
fi

getent passwd "$SERVICE_USER" >/dev/null || \
  die "System user ${SERVICE_USER} is missing after installation."

log "Writing Axiom env file, collector config, and systemd drop-in"
write_env_file "$WORKDIR"
write_config "$WORKDIR"
write_dropin "$WORKDIR"
ensure_storage_dir
ensure_journal_access
validate_config

log "Enabling and restarting ${SERVICE_NAME}"
systemctl daemon-reload
systemctl enable "$SERVICE_NAME"
systemctl restart "$SERVICE_NAME"
systemctl --no-pager --full status "$SERVICE_NAME" || true

printf '\nDone. Host journald logs -> %s  and host metrics -> %s  via https://%s\n' \
  "$AXIOM_LOGS_DATASET" "$AXIOM_METRICS_DATASET" "$AXIOM_DOMAIN"
printf 'Token stored in %s (mode 600). Check logs with: journalctl -u %s -f\n' \
  "$ENV_FILE" "$SERVICE_NAME"
