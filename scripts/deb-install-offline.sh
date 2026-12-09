#!/bin/bash
#
# Offline installer for the Middleware Agent (mw-agent) on Debian/Ubuntu.
#
# Same result as scripts/deb-install.sh, but makes no network calls at all:
# no APT repository, no GPG key download, no GitHub version lookup and no
# install tracking. It installs a mw-agent .deb that was downloaded on another
# machine and copied here.
#
# ─── On a machine WITH internet ───────────────────────────────────────────────
#   V=2.0.3; ARCH=amd64        # ARCH: amd64 or arm64 (`dpkg --print-architecture` on the target)
#   curl -fLO "https://apt.middleware.io/public/pool/main/m/mw-agent/mw-agent_${V}_${ARCH}.deb"
#   Copy the .deb and this script to the same folder on the target.
#   (One host, no redirects: easy to allowlist. To verify the package, also
#   fetch checksums.txt from https://github.com/middleware-labs/mw-agent/releases/download/${V}/
#   and put it next to the .deb; it redirects to release-assets.githubusercontent.com.)
#
# ─── On the target (no internet) ──────────────────────────────────────────────
#   sudo MW_API_KEY=<key> MW_TARGET=https://<uid>.middleware.io:443 \
#     bash deb-install-offline.sh ./mw-agent_2.0.3_amd64.deb
#
# The .deb can also be given as MW_DEB_PATH. Every MW_* variable that
# deb-install.sh accepts (MW_HOST_TAGS, MW_REMOTE_MANAGEMENT, MW_AGENT_FEATURES_*,
# MW_AUTO_START, ...) works the same way here, because the package's own postinst
# reads them.
#
# Offline-only options:
#   MW_FETCH_ACCOUNT_OTEL_CONFIG
#                       Default here: false. The collector runs from the local
#                       /etc/mw-agent/otel-config.yaml (seeded from the package's
#                       otel-fallback.yaml) instead of waiting for the account
#                       config from Middleware, which never arrives offline. Set
#                       true if the host can reach Middleware.
#   MW_HTTPS_PROXY     Proxy the agent uses to reach MW_TARGET, e.g.
#                       http://proxy.internal:3128. Written to a systemd drop-in
#                       so package upgrades keep it.
#   MW_NO_PROXY         Hosts that bypass the proxy (default: localhost,127.0.0.1,::1).
#   MW_SKIP_CHECKSUM    Set to true to silence the warning when there is no
#                       checksums.txt next to the .deb. (A checksums.txt that is
#                       present is always checked.)
#   MW_INJECTOR_DEB_PATH
#                       Local opentelemetry-injector .deb. Installed only when
#                       MW_ENABLE_INJECTOR=true.
#
# Note: the host still needs a route to MW_TARGET (directly, through
# MW_HTTPS_PROXY, or to an internal gateway) for data to reach Middleware.

# ─── Logging helpers ──────────────────────────────────────────────────────────

log_info()    { echo "[INFO]  $*"; }
log_ok()      { echo "[OK]    $*"; }
log_warn()    { echo "[WARN]  $*"; }
log_error()   { echo "[ERROR] $*"; }

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

# Positional argument wins over MW_DEB_PATH.
if [ -n "$1" ]; then
  MW_DEB_PATH="$1"
fi

if [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

required_commands=("sudo" "mkdir" "touch" "tee" "date" "uname" "sed" "tr" "systemctl" "chmod" "dpkg" "dpkg-deb" "sha256sum")
missing_commands=()
for cmd in "${required_commands[@]}"; do
  if ! command_exists "$cmd"; then
    missing_commands+=("$cmd")
  fi
done
if [ ${#missing_commands[@]} -gt 0 ]; then
  log_error "The following required commands are missing: ${missing_commands[*]}"
  log_error "Please install them and run the script again."
  exit 1
fi

LOG_FILE="/var/log/mw-agent/apt-offline-installation-$(date +%s).log"
sudo mkdir -p /var/log/mw-agent
sudo touch "$LOG_FILE"
sudo chmod 600 "$LOG_FILE"
sudo chown "$(id -u)" "$LOG_FILE"

exec > >(tee -a "$LOG_FILE") 2>&1

function force_continue {
  read -r -p "Do you still want to continue? (y|N): " response
  case "$response" in
    [yY])
      echo "Continuing with the script..."
      ;;
    [nN])
      echo "Exiting script..."
      exit 1
      ;;
    *)
      echo "Invalid input. Please enter 'yes' or 'no'."
      force_continue
      ;;
  esac
}

# Runs a command as root, passing MW_* and OTEL_* through sudo (which would
# otherwise drop them before the package's postinst can read them).
run_cmd() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    local env_args=()
    while IFS='=' read -r name value; do
      env_args+=("${name}=${value}")
    done < <(env | grep '^MW_\|^OTEL_')
    sudo "${env_args[@]}" "$@"
  fi
}

version_lt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]
}

is_true() {
  case "$(echo "$1" | tr '[:upper:]' '[:lower:]')" in
    1|t|true) return 0 ;;
    *)        return 1 ;;
  esac
}

# ─── Package checks ───────────────────────────────────────────────────────────

if [ -z "${MW_DEB_PATH}" ]; then
  log_error "No mw-agent .deb given. Usage: bash $0 /path/to/mw-agent_<version>_<arch>.deb"
  exit 1
fi
if [ ! -f "${MW_DEB_PATH}" ]; then
  log_error "File not found: ${MW_DEB_PATH}"
  exit 1
fi
MW_DEB_PATH="$(cd "$(dirname "${MW_DEB_PATH}")" && pwd)/$(basename "${MW_DEB_PATH}")"

DEB_PACKAGE=$(dpkg-deb -f "${MW_DEB_PATH}" Package 2>/dev/null)
DEB_VERSION=$(dpkg-deb -f "${MW_DEB_PATH}" Version 2>/dev/null)
DEB_ARCH=$(dpkg-deb -f "${MW_DEB_PATH}" Architecture 2>/dev/null)

if [ "${DEB_PACKAGE}" != "mw-agent" ]; then
  log_error "${MW_DEB_PATH} is not a mw-agent package (Package: '${DEB_PACKAGE:-unreadable}')."
  exit 1
fi

# Verify against the release's checksums.txt when it is next to the .deb.
CHECKSUMS_FILE="$(dirname "${MW_DEB_PATH}")/checksums.txt"
DEB_NAME="$(basename "${MW_DEB_PATH}")"
if [ -f "${CHECKSUMS_FILE}" ]; then
  EXPECTED_SHA=$(awk -v f="${DEB_NAME}" '$2 == f || $2 == "*"f {print $1}' "${CHECKSUMS_FILE}" | head -n 1)
  ACTUAL_SHA=$(sha256sum "${MW_DEB_PATH}" | awk '{print $1}')
  if [ -z "${EXPECTED_SHA}" ]; then
    log_error "${DEB_NAME} is not listed in ${CHECKSUMS_FILE}. Was the file renamed?"
    exit 1
  fi
  if [ "${EXPECTED_SHA}" != "${ACTUAL_SHA}" ]; then
    log_error "Checksum mismatch for ${DEB_NAME}: expected ${EXPECTED_SHA}, got ${ACTUAL_SHA}."
    log_error "The file is corrupt or incomplete. Copy it again."
    exit 1
  fi
  log_ok "Checksum verified (${ACTUAL_SHA})."
elif is_true "${MW_SKIP_CHECKSUM}"; then
  log_info "No checksums.txt next to the .deb; verification skipped (MW_SKIP_CHECKSUM=${MW_SKIP_CHECKSUM})."
else
  log_warn "No checksums.txt next to ${DEB_NAME}; installing without verifying it."
  log_warn "To verify, put the release's checksums.txt next to the .deb. Set MW_SKIP_CHECKSUM=true to hide this warning."
fi

if [ -n "${MW_VERSION}" ] && [ "${MW_VERSION#v}" != "${DEB_VERSION}" ]; then
  log_error "MW_VERSION=${MW_VERSION} but ${DEB_NAME} is version ${DEB_VERSION}. Unset MW_VERSION or use the matching .deb."
  exit 1
fi
MW_VERSION="${DEB_VERSION}"
export MW_VERSION

# ─── Host checks ──────────────────────────────────────────────────────────────

if [ "$(uname -s)" != "Linux" ]; then
  log_warn "This machine is not running Linux. The script is designed to run on a Linux machine."
  force_continue
fi

echo ""
log_info "Middleware Agent Offline Install Script"
log_info "Date: $(date -u)"
log_info "Host: $(hostname) | Kernel: $(uname -r) | Arch: $(uname -m)"
log_info "Package: ${MW_DEB_PATH}"
log_info "Version: ${MW_VERSION}"
echo ""

if [ -f /etc/os-release ]; then
  # shellcheck source=/dev/null
  source /etc/os-release
  case "$ID" in
    debian|ubuntu)
      log_ok "OS detected: $ID"
      ;;
    *)
      case "$ID_LIKE" in
        *debian*|*ubuntu*)
          log_ok "OS detected: $ID (ID_LIKE: $ID_LIKE)"
          ;;
        *)
          log_warn "This is not a Debian based Linux distribution."
          force_continue
          ;;
      esac
  esac
else
  log_warn "/etc/os-release file not found. Unable to determine the distribution."
  force_continue
fi

if [ "${MW_DETECTED_ARCH}" = "" ]; then
  MW_DETECTED_ARCH=$(dpkg --print-architecture)
  log_info "CPU architecture detected: ${MW_DETECTED_ARCH}"
else
  log_info "CPU architecture provided: ${MW_DETECTED_ARCH}"
fi
export MW_DETECTED_ARCH

if [ "${DEB_ARCH}" != "${MW_DETECTED_ARCH}" ]; then
  log_error "${DEB_NAME} is built for ${DEB_ARCH}, but this host is ${MW_DETECTED_ARCH}."
  log_error "Download mw-agent_${MW_VERSION}_${MW_DETECTED_ARCH}.deb instead."
  exit 1
fi

if [ "${MW_AGENT_HOME}" = "" ]; then
  MW_AGENT_HOME=/opt/mw-agent
fi
export MW_AGENT_HOME

MW_AGENT_BINARY=mw-agent
export MW_AGENT_BINARY

if [ "${MW_AUTO_START}" = "" ]; then
  MW_AUTO_START=true
fi
export MW_AUTO_START

if [ "${MW_API_KEY}" = "" ]; then
  log_error "MW_API_KEY environment variable is required and is not set."
  force_continue
fi
export MW_API_KEY

if [ "${MW_TARGET}" = "" ]; then
  log_error "MW_TARGET environment variable is required and is not set."
  force_continue
fi
export MW_TARGET

# ─── Remote management (OpAMP) ────────────────────────────────────────────────

if [ "${MW_REMOTE_MANAGEMENT}" = "" ]; then
  MW_REMOTE_MANAGEMENT=false
fi
export MW_REMOTE_MANAGEMENT

if [ "${MW_REMOTE_MANAGEMENT}" = true ] && version_lt "${MW_VERSION}" "2.0.0~"; then
  log_error "Remote management (MW_REMOTE_MANAGEMENT=true) needs Middleware Agent 2.0.0 or later; ${DEB_NAME} is ${MW_VERSION}."
  log_error "Use a 2.0.0+ package, or install without MW_REMOTE_MANAGEMENT. Nothing was installed and no service was changed."
  exit 1
fi

if [ "${MW_AGENT_GROUP}" = "" ]; then
  MW_AGENT_GROUP=default
fi
export MW_AGENT_GROUP

if [ "${MW_OPAMP_SERVER_URL}" = "" ]; then
  if [ -n "${MW_TARGET}" ]; then
    opamp_host="${MW_TARGET#*://}"
    opamp_host="${opamp_host%%/*}"
    case "${MW_TARGET}" in
      http://*) opamp_scheme=ws ;;
      *)        opamp_scheme=wss ;;
    esac
    MW_OPAMP_SERVER_URL="${opamp_scheme}://${opamp_host}/v1/opamp"
  else
    MW_OPAMP_SERVER_URL="ws://localhost:4320/v1/opamp"
  fi
fi
export MW_OPAMP_SERVER_URL

MW_AGENT_SERVICE=mw-agent
if [ "${MW_REMOTE_MANAGEMENT}" = true ]; then
  MW_AGENT_SERVICE=mw-agent-opamp
fi

for var in MW_API_URL_FOR_SYNTHETIC_MONITORING MW_AGENT_FEATURES_SYNTHETIC_MONITORING \
           MW_AGENT_FEATURES_CLOUD_NETWORK_MONITORING MW_AGENT_FEATURES_EBPF_APM; do
  if [ -n "${!var}" ]; then
    export "${var?}"
  fi
done

if [ -z "${MW_AGENT_FEATURES_REPORT_SERVICES}" ]; then
  MW_AGENT_FEATURES_REPORT_SERVICES=false
fi
export MW_AGENT_FEATURES_REPORT_SERVICES

# By default the agent starts its collector only after fetching the account's
# OTel config from Middleware, so on a host that can't reach Middleware it runs
# but collects nothing. Offline, default to the local config instead
# (/etc/mw-agent/otel-config.yaml, seeded from the package's otel-fallback.yaml).
# Set MW_FETCH_ACCOUNT_OTEL_CONFIG=true when the host can reach Middleware
# (directly or through MW_HTTPS_PROXY) and should use the account config.
if [ -z "${MW_FETCH_ACCOUNT_OTEL_CONFIG}" ]; then
  MW_FETCH_ACCOUNT_OTEL_CONFIG=false
fi
export MW_FETCH_ACCOUNT_OTEL_CONFIG

if [ "${MW_ENABLE_INJECTOR}" = "" ]; then
  MW_ENABLE_INJECTOR=false
fi
export MW_ENABLE_INJECTOR

MW_OBI_EMBEDDED_SINCE="2.0.1"
MW_OBI_EMBEDDED=false
if ! version_lt "${MW_VERSION}" "${MW_OBI_EMBEDDED_SINCE}~"; then
  MW_OBI_EMBEDDED=true
fi

# ─── eBPF preflight (same checks as deb-install.sh) ───────────────────────────

ebpf_preflight_check() {
  local failed=0
  local kernel kernel_major kernel_minor btf_found path lockdown

  kernel=$(uname -r)
  kernel_major=$(echo "$kernel" | cut -d. -f1)
  kernel_minor=$(echo "$kernel" | cut -d. -f2 | sed 's/[^0-9].*//')
  if [ $(( kernel_major * 1000 + kernel_minor )) -lt 5008 ]; then
    log_warn "eBPF preflight: kernel ${kernel} is not supported (needs 5.8 or later)."
    failed=1
  fi

  btf_found=false
  for path in /sys/kernel/btf/vmlinux \
    "/boot/vmlinux-${kernel}" \
    "/lib/modules/${kernel}/vmlinux-${kernel}" \
    "/lib/modules/${kernel}/build/vmlinux" \
    "/usr/lib/modules/${kernel}/kernel/vmlinux" \
    "/usr/lib/debug/boot/vmlinux-${kernel}" \
    "/usr/lib/debug/boot/vmlinux-${kernel}.debug" \
    "/usr/lib/debug/lib/modules/${kernel}/vmlinux"; do
    if [ -e "$path" ]; then
      btf_found=true
      break
    fi
  done
  if [ "$btf_found" = false ]; then
    log_warn "eBPF preflight: the kernel has no BTF (/sys/kernel/btf/vmlinux not found; needs CONFIG_DEBUG_INFO_BTF=y)."
    failed=1
  fi

  case "$(uname -m)" in
    x86_64|aarch64) ;;
    *)
      log_warn "eBPF preflight: architecture $(uname -m) is not supported (needs x86_64 or aarch64)."
      failed=1
      ;;
  esac

  lockdown=$(cat /sys/kernel/security/lockdown 2>/dev/null)
  if echo "$lockdown" | grep -q '\[confidentiality\]'; then
    log_warn "eBPF preflight: kernel lockdown is in confidentiality mode, which blocks the agent's eBPF programs."
    failed=1
  fi

  return "$failed"
}

if [ "${MW_OBI_EMBEDDED}" = true ]; then
  log_info "Checking whether this host can run eBPF (cloud network monitoring, eBPF APM)..."
  if ebpf_preflight_check; then
    log_ok "eBPF preflight passed: cloud network monitoring and eBPF APM can run on this host."
  else
    log_warn "This host can't run cloud network monitoring or eBPF APM. Installing the agent anyway; its other features are unaffected."
    for feature in MW_AGENT_FEATURES_CLOUD_NETWORK_MONITORING MW_AGENT_FEATURES_EBPF_APM; do
      if is_true "${!feature}"; then
        log_warn "${feature} is enabled but won't work on this host."
      fi
    done
  fi
fi

log_info "The host agent will monitor all '.log' files inside your /var/log directory recursively [/var/log/**/*.log]"

# ─── Proxy (optional) ─────────────────────────────────────────────────────────
# A systemd drop-in, not /etc/mw-agent/mw-agent.env: the package's postinst
# rewrites that file on every install. Written before the install so the
# postinst's own (re)start already goes through the proxy.

PROXY_DROPIN_DIR_AGENT=/etc/systemd/system/mw-agent.service.d
PROXY_DROPIN_DIR_OPAMP=/etc/systemd/system/mw-agent-opamp.service.d
if [ -n "${MW_HTTPS_PROXY}" ]; then
  MW_NO_PROXY="${MW_NO_PROXY:-localhost,127.0.0.1,::1}"
  for dir in "${PROXY_DROPIN_DIR_AGENT}" "${PROXY_DROPIN_DIR_OPAMP}"; do
    sudo mkdir -p "$dir"
    printf '[Service]\nEnvironment="HTTPS_PROXY=%s"\nEnvironment="HTTP_PROXY=%s"\nEnvironment="NO_PROXY=%s"\n' \
      "${MW_HTTPS_PROXY}" "${MW_HTTPS_PROXY}" "${MW_NO_PROXY}" | sudo tee "$dir/proxy.conf" > /dev/null
  done
  sudo systemctl daemon-reload
  log_ok "Proxy ${MW_HTTPS_PROXY} configured for ${MW_AGENT_SERVICE} (NO_PROXY=${MW_NO_PROXY})."
else
  # Re-running without MW_HTTPS_PROXY removes a proxy set by an earlier run.
  removed_proxy=false
  for dir in "${PROXY_DROPIN_DIR_AGENT}" "${PROXY_DROPIN_DIR_OPAMP}"; do
    if sudo test -f "$dir/proxy.conf"; then
      sudo rm -f "$dir/proxy.conf"
      removed_proxy=true
    fi
  done
  if [ "${removed_proxy}" = true ]; then
    sudo systemctl daemon-reload
    log_info "Removed the proxy set by an earlier install (MW_HTTPS_PROXY is not set)."
  fi
fi

# ─── Install ──────────────────────────────────────────────────────────────────
# dpkg -i reinstalls when the same version is already present, so the postinst
# always runs and applies this configuration (deb-install.sh needs --reinstall
# for that with apt-get).

if ! dpkg-query -W -f='${Status}' libc6 2>/dev/null | grep -q "install ok installed"; then
  log_error "Package dependency libc6 is not installed."
  exit 1
fi

if [ "$(dpkg-query -W -f='${Status} ${Version}' "${MW_AGENT_BINARY}" 2>/dev/null)" = "install ok installed ${MW_VERSION}" ]; then
  log_info "Middleware Agent ${MW_VERSION} is already installed; reinstalling it to apply this configuration."
fi

log_info "Installing Middleware Agent ${MW_VERSION} from ${DEB_NAME}..."
if ! run_cmd dpkg -i "${MW_DEB_PATH}"; then
  log_error "Failed to install Middleware Agent."
  exit 1
fi

sudo systemctl daemon-reload

# Local collector config for standalone mode. The postinst writes
# fetch-account-otel-config only when it creates agent-config.yaml, so set it
# here too for reinstalls over an existing config.
AGENT_CONFIG=/etc/mw-agent/agent-config.yaml
OTEL_CONFIG=/etc/mw-agent/otel-config.yaml
OTEL_FALLBACK=/etc/mw-agent/otel-fallback.yaml
if [ "${MW_REMOTE_MANAGEMENT}" != true ] && sudo test -f "${AGENT_CONFIG}"; then
  if sudo grep -q "^fetch-account-otel-config:" "${AGENT_CONFIG}"; then
    sudo sed -i "s|^fetch-account-otel-config:.*|fetch-account-otel-config: ${MW_FETCH_ACCOUNT_OTEL_CONFIG}|" "${AGENT_CONFIG}"
  else
    echo "fetch-account-otel-config: ${MW_FETCH_ACCOUNT_OTEL_CONFIG}" | sudo tee -a "${AGENT_CONFIG}" > /dev/null
  fi
  log_ok "fetch-account-otel-config: ${MW_FETCH_ACCOUNT_OTEL_CONFIG} in ${AGENT_CONFIG}"

  if [ "${MW_FETCH_ACCOUNT_OTEL_CONFIG}" = false ]; then
    if sudo test -f "${OTEL_CONFIG}"; then
      log_info "${OTEL_CONFIG} already exists; keeping it."
    elif sudo test -f "${OTEL_FALLBACK}"; then
      # otel-config.yaml.sample is out of date (pre-2.x component names such
      # as 'filelog') and fails to load; the fallback config matches the binary.
      sudo cp "${OTEL_FALLBACK}" "${OTEL_CONFIG}"
      sudo chown mw-agent:mw-agent "${OTEL_CONFIG}" 2>/dev/null || true
      sudo chmod 644 "${OTEL_CONFIG}"
      log_ok "Created ${OTEL_CONFIG} from ${OTEL_FALLBACK}."
    else
      log_error "${OTEL_FALLBACK} is not in this package, so there is no local collector config."
      log_error "Provide ${OTEL_CONFIG} yourself, or use a 2.0.0+ package."
      exit 1
    fi
  fi
fi

if ! grep -q "/opt/mw-agent/bin" ~/.bashrc 2>/dev/null; then
  echo "export PATH=/opt/mw-agent/bin:\$PATH" >> ~/.bashrc
  log_ok "Added /opt/mw-agent/bin to PATH in ~/.bashrc"
else
  log_info "/opt/mw-agent/bin is already in PATH."
fi
if [ -f "$HOME/.zshrc" ] && ! grep -q "/opt/mw-agent/bin" "$HOME/.zshrc"; then
  echo "export PATH=/opt/mw-agent/bin:\$PATH" >> "$HOME/.zshrc"
  log_ok "Added /opt/mw-agent/bin to PATH in ~/.zshrc"
fi

if [ "${MW_REMOTE_MANAGEMENT}" = true ]; then
  sudo systemctl disable mw-agent >/dev/null 2>&1 || true
else
  sudo systemctl disable mw-agent-opamp >/dev/null 2>&1 || true
fi

log_info "Enabling ${MW_AGENT_SERVICE} service..."
if ! sudo systemctl enable "${MW_AGENT_SERVICE}"; then
  log_error "Failed to enable Middleware Agent service."
  exit 1
fi
log_ok "Service enabled to start on boot."

if [ "${MW_AUTO_START}" = true ]; then
  log_info "Starting ${MW_AGENT_SERVICE}..."
  sudo systemctl restart "${MW_AGENT_SERVICE}"
  sleep 3
  if sudo systemctl is-active --quiet "${MW_AGENT_SERVICE}"; then
    log_ok "${MW_AGENT_SERVICE} is running."
  else
    log_error "${MW_AGENT_SERVICE} did not stay up. Check: journalctl -u ${MW_AGENT_SERVICE} -n 50"
  fi

  # The collector starts a few seconds after the service; check its OTLP port.
  MW_AGENT_HTTP_PORT="${MW_AGENT_HTTP_PORT:-9320}"
  collector_up=false
  for _ in $(seq 1 20); do
    if command_exists timeout && timeout 2 bash -c "</dev/tcp/127.0.0.1/${MW_AGENT_HTTP_PORT}" 2>/dev/null; then
      collector_up=true
      break
    fi
    sleep 2
  done
  if [ "${collector_up}" = true ]; then
    log_ok "Collector is up: OTLP/HTTP listening on port ${MW_AGENT_HTTP_PORT}."
  else
    log_warn "Collector is not listening on port ${MW_AGENT_HTTP_PORT} yet. Check: journalctl -u ${MW_AGENT_SERVICE} -n 50"
  fi
fi

# ─── Connectivity check (warn only) ───────────────────────────────────────────
# Installing offline works; sending data does not without a route to MW_TARGET.

if [ -n "${MW_TARGET}" ] && [ -z "${MW_HTTPS_PROXY}" ]; then
  target_hostport="${MW_TARGET#*://}"
  target_hostport="${target_hostport%%/*}"
  target_host="${target_hostport%%:*}"
  target_port="${target_hostport##*:}"
  if [ "${target_port}" = "${target_hostport}" ]; then
    case "${MW_TARGET}" in
      http://*) target_port=80 ;;
      *)        target_port=443 ;;
    esac
  fi
  if command_exists timeout && timeout 5 bash -c "</dev/tcp/${target_host}/${target_port}" 2>/dev/null; then
    log_ok "MW_TARGET ${target_host}:${target_port} is reachable from this host."
  else
    log_warn "Can't reach MW_TARGET ${target_host}:${target_port} from this host."
    log_warn "The agent is installed, but no data will reach Middleware until it can: open egress to"
    log_warn "${target_host}:${target_port}, or re-run with MW_HTTPS_PROXY=http://<proxy>:<port>."
  fi
fi

log_ok "Middleware Agent installation completed successfully."

echo ""
echo "================================================================="
echo "  Middleware Agent v${MW_VERSION} (${MW_DETECTED_ARCH}) installed successfully (offline)"
echo "================================================================="
echo ""
echo "  Binary:        ${MW_AGENT_HOME}/bin/${MW_AGENT_BINARY}"
echo "  Service:       ${MW_AGENT_SERVICE}"
if [ "${MW_REMOTE_MANAGEMENT}" = true ]; then
  echo "  Mode:          Remote management (OpAMP)"
  echo "  OpAMP server:  ${MW_OPAMP_SERVER_URL}"
  echo "  Agent group:   ${MW_AGENT_GROUP}"
fi
if [ -n "${MW_HTTPS_PROXY}" ]; then
  echo "  Proxy:         ${MW_HTTPS_PROXY}"
fi
echo "  Log file:      ${LOG_FILE}"
echo ""
echo "  Useful commands:"
printf '    %-35s# Check service status\n' "systemctl status ${MW_AGENT_SERVICE}"
printf '    %-35s# Follow logs\n'          "journalctl -u ${MW_AGENT_SERVICE} -f"
printf '    %-35s# Restart\n'              "systemctl restart ${MW_AGENT_SERVICE}"
printf '    %-35s# Stop\n'                 "systemctl stop ${MW_AGENT_SERVICE}"
echo ""

# ─── OTel Injector (optional, local .deb only) ────────────────────────────────

if [ "${MW_ENABLE_INJECTOR}" = true ]; then
  if [ -z "${MW_INJECTOR_DEB_PATH}" ] || [ ! -f "${MW_INJECTOR_DEB_PATH}" ]; then
    log_warn "MW_ENABLE_INJECTOR=true needs MW_INJECTOR_DEB_PATH pointing to a downloaded opentelemetry-injector .deb. Skipping; core agent monitoring is unaffected."
  elif [ "$(dpkg-deb -f "${MW_INJECTOR_DEB_PATH}" Architecture 2>/dev/null)" != "${MW_DETECTED_ARCH}" ]; then
    log_warn "${MW_INJECTOR_DEB_PATH} is not built for ${MW_DETECTED_ARCH}. Skipping the injector."
  elif sudo dpkg -i "${MW_INJECTOR_DEB_PATH}"; then
    log_ok "OpenTelemetry Injector $(dpkg-deb -f "${MW_INJECTOR_DEB_PATH}" Version) installed."
  else
    log_warn "OpenTelemetry Injector installation did not complete; continuing without it. Core agent monitoring is unaffected."
  fi
else
  log_info "OTel Injector installation skipped (MW_ENABLE_INJECTOR=${MW_ENABLE_INJECTOR})."
fi

# ─── OBI ──────────────────────────────────────────────────────────────────────

if [ "${MW_OBI_EMBEDDED}" = true ]; then
  log_info "Middleware Agent ${MW_VERSION} runs OBI itself (MW_AGENT_FEATURES_CLOUD_NETWORK_MONITORING, MW_AGENT_FEATURES_EBPF_APM)."
elif is_true "${MW_ENABLE_OBI:-true}"; then
  log_warn "The standalone OBI Agent (needed for mw-agent < ${MW_OBI_EMBEDDED_SINCE}) can't be installed offline. Use a ${MW_OBI_EMBEDDED_SINCE}+ package to get eBPF features."
fi

exit 0
