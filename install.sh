#!/usr/bin/env bash
#
# Install or upgrade OpenTelemetry Collector Contrib on a Linux VM/VPS and
# ship host journald logs (warnings and worse, no container logs) to a
# self-hosted OpenObserve over OTLP/HTTP.
#
# Logs only: host metrics are not collected here (use Beszel or similar).
#
# Safe to rerun: existing otelcol-contrib installs are detected, the package
# is upgraded when a newer release is requested, and the collector config,
# env file, and systemd unit drop-in are rewritten before the service
# restarts.
#
# New or existing machine (idempotent; safe to rerun):
#   curl -fsSL https://raw.githubusercontent.com/imp-coders/axiom-otel/main/install.sh \
#     | sudo env O2_ENDPOINT=https://openobserve.example.com O2_USER=user@example.com O2_TOKEN=YOUR_TOKEN bash
#
# On later runs you can omit O2_ENDPOINT, O2_USER and O2_TOKEN if
# /etc/otelcol-contrib/openobserve.env already exists.
#
# Required on first run:
#   O2_ENDPOINT   Base URL of OpenObserve, e.g. https://openobserve.example.com
#                 (no default; a trailing slash or trailing /api/<org> is stripped)
#   O2_USER       OpenObserve user email (or service account) used for ingest
#   O2_TOKEN      Password or ingestion token for O2_USER
#                 (never commit it; stored in /etc/otelcol-contrib/openobserve.env, mode 600)
#
# Optional:
#   O2_ORG             OpenObserve organization   default: default
#   O2_STREAM          Target logs stream         default: hosts_logs
#   JOURNALD_PRIORITY  Least severe journald priority to ship
#                      (emerg alert crit err warning notice info debug)
#                      default: warning
#   OTELCOL_VERSION    default: latest  (for example v0.167.0)
#
# Migration from the Axiom version of this installer:
#   /etc/otelcol-contrib/axiom.env is left in place but no longer used.
#   The old drop-in 10-axiom.conf that loaded it is removed.
#
# Docs: https://openobserve.ai/docs/ingestion/logs/otlp/

set -euo pipefail
umask 077

CONF_DIR=/etc/otelcol-contrib
ENV_FILE=${CONF_DIR}/openobserve.env
OLD_AXIOM_ENV_FILE=${CONF_DIR}/axiom.env
CONFIG_FILE=${CONF_DIR}/config.yaml
DROPIN_DIR=/etc/systemd/system/otelcol-contrib.service.d
DROPIN_FILE=${DROPIN_DIR}/10-openobserve.conf
OLD_AXIOM_DROPIN=${DROPIN_DIR}/10-axiom.conf
STORAGE_DIR=/var/lib/otelcol-contrib/file_storage
SERVICE_NAME=otelcol-contrib
SERVICE_USER=otelcol-contrib
RELEASES_API=https://api.github.com/repos/open-telemetry/opentelemetry-collector-releases/releases
RELEASES_DOWNLOAD=https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download
DEFAULT_ORG=default
DEFAULT_STREAM=hosts_logs
DEFAULT_PRIORITY=warning
USER_AGENT=axiom-otel.sh

O2_ENDPOINT=${O2_ENDPOINT:-}
O2_ORG=${O2_ORG:-}
O2_USER=${O2_USER:-}
O2_TOKEN=${O2_TOKEN:-}
O2_STREAM=${O2_STREAM:-}
JOURNALD_PRIORITY=${JOURNALD_PRIORITY:-}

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

# Read KEY from a systemd EnvironmentFile written by this script (double-quoted values).
envfile_get() {
  local key=$1
  local file=$2
  local line value

  [[ -r $file ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    case $line in
      "${key}="*)
        value=${line#*=}
        if [[ $value == \"*\" ]]; then
          value=${value#\"}
          value=${value%\"}
          value=${value//\\\"/\"}
          value=${value//\\\\/\\}
        fi
        printf '%s' "$value"
        return 0
        ;;
    esac
  done < "$file"
}

# Print VALUE as a double-quoted systemd EnvironmentFile value.
envfile_quote() {
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  printf '"%s"' "$value"
}

require_single_line() {
  local label=$1
  local value=$2
  [[ $value != *$'\n'* && $value != *$'\r'* ]] || die "${label} must be a single line."
}

require_name() {
  local label=$1
  local value=$2
  [[ $value =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,126}$ ]] || \
    die "${label} has an invalid value: ${value}"
}

normalize_endpoint() {
  local endpoint=$1
  endpoint=${endpoint%/}
  # Tolerate a copied UI URL that already includes /api/<org>.
  if [[ $endpoint =~ ^(https?://.+)/api/[^/]+$ ]]; then
    endpoint=${BASH_REMATCH[1]}
  fi
  endpoint=${endpoint%/}
  printf '%s' "$endpoint"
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
    # shellcheck disable=SC2016 # rpm format string, not a shell variable
    rpm -q --qf '${VERSION}' "$SERVICE_NAME"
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
      die "OTELCOL_VERSION must be 'latest' or a semver like v0.167.0 (got: $1)"
    printf '%s' "$requested"
    return 0
  fi

  tag=$(curl -fsSL -A "$USER_AGENT" -H 'Accept: application/vnd.github+json' \
    "${RELEASES_API}/latest" | sed -nE 's/.*"tag_name":[[:space:]]*"v?([^"]+)".*/\1/p' | head -n1)
  if [[ -z $tag ]]; then
    # shellcheck disable=SC2016 # curl write-out variable, not a shell variable
    tag=$(curl -fsSLI -A "$USER_AGENT" -o /dev/null -w '${url_effective}' \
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
  local tmp=$1/openobserve.env
  {
    printf '%s\n' '# Managed by axiom-otel install.sh (OpenObserve). Do not put this file in version control.'
    printf 'O2_ENDPOINT=%s\n' "$(envfile_quote "$O2_ENDPOINT")"
    printf 'O2_ORG=%s\n' "$(envfile_quote "$O2_ORG")"
    printf 'O2_USER=%s\n' "$(envfile_quote "$O2_USER")"
    printf 'O2_TOKEN=%s\n' "$(envfile_quote "$O2_TOKEN")"
    printf 'O2_STREAM=%s\n' "$(envfile_quote "$O2_STREAM")"
    printf 'JOURNALD_PRIORITY=%s\n' "$(envfile_quote "$JOURNALD_PRIORITY")"
  } > "$tmp"
  atomic_install "$tmp" "$ENV_FILE" 0600 root root
}

write_config() {
  local tmp=$1/config.yaml
  cat > "$tmp" <<'EOF'
# Managed by axiom-otel install.sh (OpenObserve). Local edits are overwritten on rerun.
#
# Logs only: journald -> OpenObserve OTLP/HTTP.
#   POST ${O2_ENDPOINT}/api/${O2_ORG}/v1/logs
#   Authorization: Basic base64(O2_USER:O2_TOKEN)   (added by the basic_auth extension)
#   stream-name: ${O2_STREAM}
#
# Disk-friendly defaults: journald priority warning and worse, container logs
# dropped (application logs are collected elsewhere), noisy journald fields removed.

extensions:
  file_storage/journald:
    directory: /var/lib/otelcol-contrib/file_storage
    create_directory: true
  basic_auth/openobserve:
    client_auth:
      username: ${env:O2_USER}
      password: ${env:O2_TOKEN}

receivers:
  journald:
    start_at: end
    priority: ${env:JOURNALD_PRIORITY}
    convert_message_bytes: true
    storage: file_storage/journald

processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: 128
    spike_limit_mib: 32
  # Drop logs that come from containers:
  #  - Docker/Podman journald log driver and CRI add CONTAINER_* fields
  #  - Docker (systemd cgroup driver) and Podman run containers in
  #    docker-<id>.scope / libpod-<id>.scope units
  # docker.service and containerd.service daemon logs are host logs and are kept.
  filter/containers:
    error_mode: ignore
    logs:
      log_record:
        - 'IsMap(body) and (body["CONTAINER_ID"] != nil or body["CONTAINER_ID_FULL"] != nil or body["CONTAINER_NAME"] != nil or body["CONTAINER_TAG"] != nil)'
        - 'IsMap(body) and IsString(body["_SYSTEMD_UNIT"]) and IsMatch(body["_SYSTEMD_UNIT"], "^(docker|libpod)-.+\\.scope$")'
  # Remove journal bookkeeping fields that add size but little diagnostic value.
  transform/trim:
    error_mode: ignore
    log_statements:
      - context: log
        statements:
          - 'delete_matching_keys(body, "^__") where IsMap(body)'
          - 'delete_matching_keys(body, "^(_BOOT_ID|_MACHINE_ID|_CAP_EFFECTIVE|_SYSTEMD_INVOCATION_ID|_SYSTEMD_CGROUP|_SYSTEMD_SLICE|_SYSTEMD_USER_SLICE|_AUDIT_SESSION|_AUDIT_LOGINUID|_SOURCE_REALTIME_TIMESTAMP|_RUNTIME_SCOPE)$") where IsMap(body)'
  resource_detection:
    detectors: [system]
    override: false
    system:
      hostname_sources: [os]
  batch:
    timeout: 10s
    send_batch_size: 1024
    send_batch_max_size: 2048

exporters:
  otlp_http/openobserve:
    endpoint: ${env:O2_ENDPOINT}/api/${env:O2_ORG}
    auth:
      authenticator: basic_auth/openobserve
    headers:
      stream-name: ${env:O2_STREAM}
    compression: gzip
    retry_on_failure:
      enabled: true
      max_elapsed_time: 300s
    # In-memory queue only: nothing is buffered to disk on the host.
    sending_queue:
      enabled: true
      queue_size: 256

service:
  extensions: [file_storage/journald, basic_auth/openobserve]
  pipelines:
    logs:
      receivers: [journald]
      processors: [memory_limiter, filter/containers, transform/trim, resource_detection, batch]
      exporters: [otlp_http/openobserve]
EOF
  # Validate before replacing the live config, so a bad config never lands on disk.
  validate_config "$tmp"
  atomic_install "$tmp" "$CONFIG_FILE" 0640 root "$SERVICE_USER"
}

write_dropin() {
  local tmp=$1/10-openobserve.conf
  mkdir -p -- "$DROPIN_DIR"
  cat > "$tmp" <<EOF
[Service]
EnvironmentFile=${ENV_FILE}
EOF
  atomic_install "$tmp" "$DROPIN_FILE" 0644 root root
}

migrate_from_axiom() {
  if [[ -e $OLD_AXIOM_DROPIN ]]; then
    rm -f -- "$OLD_AXIOM_DROPIN"
    log "Removed old Axiom systemd drop-in ${OLD_AXIOM_DROPIN}"
  fi
  if [[ -e $OLD_AXIOM_ENV_FILE ]]; then
    log "Note: ${OLD_AXIOM_ENV_FILE} exists from the Axiom version. It is left in place but no longer used; delete it manually if you want (it contains the old Axiom token)."
  fi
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
  local file=$1
  log "Validating collector config"
  # EnvironmentFile values are not visible here; export the same ones for validate.
  O2_ENDPOINT=$O2_ENDPOINT \
  O2_ORG=$O2_ORG \
  O2_USER=$O2_USER \
  O2_TOKEN=$O2_TOKEN \
  O2_STREAM=$O2_STREAM \
  JOURNALD_PRIORITY=$JOURNALD_PRIORITY \
    otelcol-contrib validate --config="$file"
}

# --- main ---

[[ ${EUID} -eq 0 ]] || die "Run this script as root (for example with sudo env O2_ENDPOINT=... O2_USER=... O2_TOKEN=... bash)."
command -v curl >/dev/null 2>&1 || die "curl is required."
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required."
command -v systemctl >/dev/null 2>&1 || die "systemd (systemctl) is required."
command -v tar >/dev/null 2>&1 || die "tar is required."

WORKDIR=$(mktemp -d)
tmp_unit_dir=$WORKDIR
cleanup() { rm -rf -- "$WORKDIR"; }
trap cleanup EXIT

if [[ -r $ENV_FILE ]]; then
  [[ -n $O2_ENDPOINT ]] || O2_ENDPOINT=$(envfile_get O2_ENDPOINT "$ENV_FILE")
  [[ -n $O2_ORG ]] || O2_ORG=$(envfile_get O2_ORG "$ENV_FILE")
  [[ -n $O2_USER ]] || O2_USER=$(envfile_get O2_USER "$ENV_FILE")
  [[ -n $O2_TOKEN ]] || O2_TOKEN=$(envfile_get O2_TOKEN "$ENV_FILE")
  [[ -n $O2_STREAM ]] || O2_STREAM=$(envfile_get O2_STREAM "$ENV_FILE")
  [[ -n $JOURNALD_PRIORITY ]] || JOURNALD_PRIORITY=$(envfile_get JOURNALD_PRIORITY "$ENV_FILE")
fi

[[ -n $O2_ENDPOINT ]] || die "O2_ENDPOINT is required on first run (OpenObserve base URL, e.g. https://openobserve.example.com). On later runs it can be omitted if ${ENV_FILE} already exists."
[[ -n $O2_USER ]] || die "O2_USER is required on first run (OpenObserve user email). On later runs it can be omitted if ${ENV_FILE} already exists."
[[ -n $O2_TOKEN ]] || die "O2_TOKEN is required on first run (password or ingestion token). On later runs it can be omitted if ${ENV_FILE} already exists."

require_single_line O2_ENDPOINT "$O2_ENDPOINT"
require_single_line O2_USER "$O2_USER"
require_single_line O2_TOKEN "$O2_TOKEN"

O2_ENDPOINT=$(normalize_endpoint "$O2_ENDPOINT")
[[ $O2_ENDPOINT =~ ^https?://[A-Za-z0-9._~-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] || \
  die "O2_ENDPOINT must be an http(s) base URL such as https://openobserve.example.com (got: ${O2_ENDPOINT})"
case $O2_ENDPOINT in
  http://*) log "Warning: O2_ENDPOINT uses plain http; credentials and logs travel unencrypted unless this is a trusted private network." ;;
esac

O2_ORG=${O2_ORG:-$DEFAULT_ORG}
require_name O2_ORG "$O2_ORG"

O2_STREAM=${O2_STREAM:-$DEFAULT_STREAM}
if [[ $O2_STREAM == *-* ]]; then
  # OpenObserve only allows [A-Za-z0-9_:] in stream names and replaces other characters with '_'.
  log "Note: OpenObserve stores '-' in stream names as '_'; using ${O2_STREAM//-/_} instead of ${O2_STREAM}."
  O2_STREAM=${O2_STREAM//-/_}
fi
[[ $O2_STREAM =~ ^[A-Za-z0-9_:]+$ ]] || die "O2_STREAM may only contain letters, digits, '_' and ':' (got: ${O2_STREAM})"

JOURNALD_PRIORITY=${JOURNALD_PRIORITY:-$DEFAULT_PRIORITY}
case $JOURNALD_PRIORITY in
  emerg|alert|crit|err|warning|notice|info|debug|0|1|2|3|4|5|6|7) ;;
  *) die "JOURNALD_PRIORITY must be one of emerg alert crit err warning notice info debug (got: ${JOURNALD_PRIORITY})" ;;
esac

[[ $O2_USER != *:* ]] || die "O2_USER must not contain ':' (HTTP Basic auth separates user and password with ':')."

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

log "Writing OpenObserve env file, collector config, and systemd drop-in"
write_env_file "$WORKDIR"
write_config "$WORKDIR"
write_dropin "$WORKDIR"
migrate_from_axiom
ensure_storage_dir
ensure_journal_access

log "Enabling and restarting ${SERVICE_NAME}"
systemctl daemon-reload
systemctl enable "$SERVICE_NAME"
systemctl restart "$SERVICE_NAME"
systemctl --no-pager --full status "$SERVICE_NAME" || true

printf '\nDone. Host journald logs (priority %s and worse, container logs excluded) -> OpenObserve %s/api/%s/v1/logs, stream %s\n' \
  "$JOURNALD_PRIORITY" "$O2_ENDPOINT" "$O2_ORG" "$O2_STREAM"
printf 'Credentials stored in %s (mode 600). Check logs with: journalctl -u %s -f\n' \
  "$ENV_FILE" "$SERVICE_NAME"
printf 'Remember to set retention for stream %s in OpenObserve (see README, section Retention).\n' "$O2_STREAM"
