#!/usr/bin/env bash
#
# monitoring-plc installer
# Target: UniPi Patron (i.MX8MM, arm64) / Neuron (RPi CM, arm64) on Debian 12+
#         Any flash-backed Debian machine running Node-RED will work.
#
# Installs node_exporter, a Prometheus agent, and promtail. Reports on the
# machine itself and ships its journal. Process data is out of scope - that goes
# over MQTT from Node-RED directly, and is monitored at the broker.
#
# Usage:  cp .env.example .env && edit && sudo ./install.sh

set -euo pipefail

CONF_DIR=/etc/prometheus-plc
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run as root"
[[ -f "$SRC_DIR/.env" ]] || die "missing .env - copy .env.example and fill it in"

# shellcheck disable=SC1091
set -a; source "$SRC_DIR/.env"; set +a

: "${HOSTNAME:?set HOSTNAME in .env}"
: "${CENTRAL_PROMETHEUS_URL:?set CENTRAL_PROMETHEUS_URL in .env}"

export SITE="${SITE:-unknown}"
export CENTRAL_LOKI_URL="${CENTRAL_LOKI_URL:-}"
export SAMPLE_AGE_LIMIT="${SAMPLE_AGE_LIMIT:-30m}"
export BASIC_AUTH_USER="${BASIC_AUTH_USER:-}"
export BASIC_AUTH_PASSWORD="${BASIC_AUTH_PASSWORD:-}"

# Debian multiarch names match Prometheus release artifacts for amd64/arm64.
# armhf does not - Prometheus calls it armv7.
ARCH=$(dpkg --print-architecture)
case "$ARCH" in
  amd64|arm64) ;;
  armhf) ARCH=armv7 ;;
  *) die "unsupported architecture: $ARCH" ;;
esac
log "Architecture: $ARCH"

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
RUN_AVAIL=$(df -m --output=avail /run | tail -1 | tr -d ' ')
log "/run has ${RUN_AVAIL}MB available for the WAL"
[[ "$RUN_AVAIL" -ge 48 ]] || warn "less than 48MB free in /run - a long outage may fill it"

if ! systemctl is-active --quiet node-red.service; then
  warn "node-red.service is not running - is this the right machine?"
fi

log "Installing distro packages"
apt-get update -qq
apt-get install -y -qq prometheus-node-exporter curl jq gettext-base

# ---------------------------------------------------------------------------
# Prometheus binary
# ---------------------------------------------------------------------------
# node_exporter comes from apt (Bookworm ships 1.5.0 - older than upstream but
# adequate, and it updates with the distro, which matters on a machine that is
# physically inconvenient to reach). Prometheus itself must come from upstream:
# agent mode needs a recent build.
if [[ ! -x /usr/local/bin/prometheus ]]; then
  V=$(curl -fsSL https://api.github.com/repos/prometheus/prometheus/releases/latest | jq -r .tag_name | sed 's/^v//')
  log "Installing Prometheus $V ($ARCH)"
  tmp=$(mktemp -d)
  curl -fsSL "https://github.com/prometheus/prometheus/releases/download/v${V}/prometheus-${V}.linux-${ARCH}.tar.gz" \
    | tar xz -C "$tmp" --strip-components=1
  install -m 0755 "$tmp/prometheus" /usr/local/bin/prometheus
  rm -rf "$tmp"
fi

PROM_MAJOR=$(/usr/local/bin/prometheus --version 2>&1 | head -1 | grep -oP '\d+' | head -1)
[[ "$PROM_MAJOR" -ge 3 ]] || die "Prometheus $PROM_MAJOR is too old; this unit uses the --agent flag introduced in 3.0"

# ---------------------------------------------------------------------------
# Users, dirs, configs
# ---------------------------------------------------------------------------
id prometheus &>/dev/null || useradd --system --no-create-home --shell /usr/sbin/nologin prometheus
install -d -m 0750 "$CONF_DIR"

log "Rendering config"
envsubst < "$SRC_DIR/prometheus/agent.yml.template" > "$CONF_DIR/agent.yml"
chmod 0640 "$CONF_DIR/agent.yml"          # contains remote-write credentials
chown root:prometheus "$CONF_DIR/agent.yml"

install -m 0644 "$SRC_DIR/systemd/prometheus-agent.service" /etc/systemd/system/

# The systemd collector is not enabled by default in Debian's package, and
# without it there is no unit-state metric at all.
if ! grep -q 'collector.systemd' /etc/default/prometheus-node-exporter 2>/dev/null; then
  echo 'ARGS="--collector.systemd"' >> /etc/default/prometheus-node-exporter
fi

# ---------------------------------------------------------------------------
# Promtail: journald -> central Loki
# ---------------------------------------------------------------------------
# This is how Node-RED errors reach central. Node-RED logs to stdout, systemd
# captures it, promtail ships it. No change to any flow is required.
if [[ -n "$CENTRAL_LOKI_URL" ]]; then
  if [[ ! -x /usr/local/bin/promtail ]]; then
    V=$(curl -fsSL https://api.github.com/repos/grafana/loki/releases/latest | jq -r .tag_name | sed 's/^v//')
    log "Installing promtail $V ($ARCH)"
    apt-get install -y -qq unzip
    tmp=$(mktemp -d)
    curl -fsSL "https://github.com/grafana/loki/releases/download/v${V}/promtail-linux-${ARCH}.zip" -o "$tmp/p.zip"
    (cd "$tmp" && unzip -qo p.zip && install -m 0755 "promtail-linux-${ARCH}" /usr/local/bin/promtail)
    rm -rf "$tmp"
  fi
  id promtail &>/dev/null || useradd --system --no-create-home --shell /usr/sbin/nologin promtail
  envsubst < "$SRC_DIR/promtail/promtail.yml.template" > "$CONF_DIR/promtail.yml"
  chmod 0640 "$CONF_DIR/promtail.yml"; chown root:promtail "$CONF_DIR/promtail.yml"
  install -m 0644 "$SRC_DIR/systemd/promtail.service" /etc/systemd/system/
else
  warn "CENTRAL_LOKI_URL empty - skipping promtail (no Node-RED error logs will reach Loki)"
fi

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------
log "Starting services"
systemctl daemon-reload
systemctl enable --now prometheus-node-exporter.service
systemctl restart prometheus-node-exporter.service
systemctl enable --now prometheus-agent.service
[[ -n "$CENTRAL_LOKI_URL" ]] && systemctl enable --now promtail.service

sleep 5
log "Verifying"
curl -fsS localhost:9100/metrics | grep -c '^node_' | xargs -I{} echo "  node_exporter: {} metrics"
curl -fsS localhost:9090/-/ready >/dev/null && echo "  agent: ready"
echo "  active series: $(curl -fsS localhost:9090/metrics | grep -oP 'prometheus_agent_active_series \K[0-9.]+' || echo n/a)"
echo "  WAL size: $(du -sh /run/prometheus-agent 2>/dev/null | cut -f1 || echo n/a)"
if [[ -n "$CENTRAL_LOKI_URL" ]]; then
  systemctl is-active --quiet promtail && echo "  promtail: running"
fi

cat <<EOF

Done. System metrics streaming to ${CENTRAL_PROMETHEUS_URL} as host="${HOSTNAME}", site="${SITE}".

The WAL is in /run (tmpfs) and holds roughly 2h of unsent samples during an
outage. It does not survive a power cut - by design, to spare the flash.

Watch WAL growth during an outage:
  watch -n10 du -sh /run/prometheus-agent

Node-RED errors are in Loki - no flow changes needed:
  {unit="node-red.service"} |~ "(?i)error|failed"
EOF
