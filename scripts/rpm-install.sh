#!/bin/bash

# ─── Logging helpers ──────────────────────────────────────────────────────────

log_info()    { echo "[INFO]  $*"; }
log_ok()      { echo "[OK]    $*"; }
log_warn()    { echo "[WARN]  $*"; }
log_error()   { echo "[ERROR] $*"; }

# Function to check if a command exists
command_exists() {
  command -v "$1" >/dev/null 2>&1
}

# Check if required commands are available
required_commands=("sudo" "mkdir" "touch" "exec" "tee" "date" "curl" "uname" "source" "sed" "tr" "systemctl" "chmod" "rpm" "exec")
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


LOG_FILE="/var/log/mw-agent/rpm-installation-$(date +%s).log"
sudo mkdir -p /var/log/mw-agent
sudo touch "$LOG_FILE"
sudo chmod 666 "$LOG_FILE"

# Redirect both standard output (stdout) and standard error (stderr) to the log file in append mode
# using 'tee' to simultaneously write logs to the file and display them in the console.
exec > >(tee -a "$LOG_FILE") 2>&1

MW_TRACKING_TARGET="https://app.middleware.io"
if [ -n "$MW_API_URL_FOR_CONFIG_CHECK" ]; then
    export MW_TRACKING_TARGET="$MW_API_URL_FOR_CONFIG_CHECK"
fi

function send_logs {
  status=$1
  message=$2
  host_id=$(eval hostname)

  payload=$(cat <<EOF
{
  "status": "$status",
  "metadata": {
    "script": "linux-rpm",
    "status": "ok",
    "message": "$message",
    "host_id": "$host_id",
    "script_logs": "$(sed 's/$/\\n/' "$LOG_FILE" | tr -d '\n' | sed 's/"/\\\"/g')"
  }
}
EOF
)

  curl -s --location --request POST "$MW_TRACKING_TARGET"/api/v1/agent/tracking \
  --header 'Content-Type: application/json' \
  --header "mw-api-key: $MW_API_KEY" \
  --data "$payload" > /dev/null
}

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
      force_continue # Recursively call the function until valid input is received.
      ;;
  esac
}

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
# Runs an rpm/yum/dnf command with retries and backoff to tolerate transient
# package-manager lock contention (e.g. another yum/rpm process holding
# /var/lib/rpm/.rpm.lock). Retries only when the failure looks lock-related.
run_rpm_cmd_with_retry() {
  local max_attempts=5
  local delay=3
  local attempt=1
  local output
  local status

  while [ "$attempt" -le "$max_attempts" ]; do
    output=$(run_cmd "$@" 2>&1)
    status=$?
    echo "$output"

    if [ "$status" -eq 0 ]; then
      return 0
    fi

    if echo "$output" | grep -qiE "can't create transaction lock|rpm.lock|resource temporarily unavailable"; then
      log_warn "Package manager lock is held by another process (attempt ${attempt}/${max_attempts}). Retrying in ${delay}s..."
      sleep "$delay"
      attempt=$((attempt + 1))
      delay=$((delay * 2))
      continue
    fi

    # Non-lock failure: don't keep retrying.
    return "$status"
  done

  return "$status"
}

function on_exit {
  if [ $? -eq 0 ]; then
    send_logs "installed" "Script Completed"
  else
    send_logs "error" "Script Failed"
  fi
}

get_latest_mw_agent_version() {
  repo="middleware-labs/mw-agent"

  # Fetch the latest release version from GitHub API
  latest_version=$(curl --silent "https://api.github.com/repos/$repo/releases/latest" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')

  # Check if the version was fetched successfully
  if [ -z "$latest_version" ] || [ "$latest_version" = "null" ]; then
    latest_version="1.6.6"
  fi

  echo "$latest_version"
}

# Returns the latest STABLE (non-prerelease, non-draft) OpenTelemetry Injector
# release from open-telemetry/opentelemetry-packaging, or an empty string when
# there are none yet. The caller falls back to a pinned known-good version.
# Newer DEB/RPM packages are published from opentelemetry-packaging (its own
# version scheme); the legacy open-telemetry/opentelemetry-injector repo shipped
# packages up to v0.9.2 and from v0.10.0 releases only the raw libotelinject_*.so.
get_latest_otel_injector_version() {
  repo="open-telemetry/opentelemetry-packaging"

  # /releases/latest returns the newest stable release, or 404 (empty) when the
  # repo has only pre-releases, as is currently the case.
  latest_version=$(curl --silent "https://api.github.com/repos/$repo/releases/latest" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')

  if [ "$latest_version" = "null" ]; then
    latest_version=""
  fi

  echo "$latest_version"
}

trap on_exit EXIT

# recording agent installation attempt
# recording agent installation attempt
send_logs "tried" "Agent Installation Attempted"

# Check if the system is running Linux
if [ "$(uname -s)" != "Linux" ]; then
  log_warn "This machine is not running Linux. The script is designed to run on a Linux machine."
  force_continue
fi

MW_LATEST_VERSION=$(get_latest_mw_agent_version)
export MW_LATEST_VERSION

# Check if MW_VERSION is provided
if [ "${MW_VERSION}" = "" ]; then
  MW_VERSION=$MW_LATEST_VERSION
  MW_VERSION_FROM_LOOKUP=true
fi
export MW_VERSION

echo ""
log_info "Middleware Agent Install Script"
log_info "Date: $(date -u)"
log_info "Host: $(hostname) | Kernel: $(uname -r) | Arch: $(uname -m)"
log_info "Version: ${MW_VERSION}"
echo ""

# Check if /etc/os-release file exists
if [ -f /etc/os-release ]; then
  # shellcheck source=/dev/null
  source /etc/os-release
  case "$ID" in
    rhel|centos|fedora|almalinux|rocky|amzn|ol|sles|azurelinux)
      log_ok "OS detected: $ID"
      ;;
    *)
      case "$ID_LIKE" in
        rhel|centos|fedora|suse)
          log_ok "OS detected: $ID (ID_LIKE: $ID_LIKE)"
          ;;
        *)
          log_warn "This is not a RPM based Linux distribution."
          force_continue
          ;;
      esac
  esac
else
  log_warn "/etc/os-release file not found. Unable to determine the distribution."
  force_continue
fi

if [ "${MW_DETECTED_ARCH}" = "" ]; then
  MW_DETECTED_ARCH=$(uname -m)
  log_info "CPU architecture detected: ${MW_DETECTED_ARCH}"
else
  log_info "CPU architecture provided: ${MW_DETECTED_ARCH}"
fi
export MW_DETECTED_ARCH

RPM_FILE="mw-agent-${MW_VERSION}-1.${MW_DETECTED_ARCH}.rpm"


if [ "${MW_AGENT_HOME}" = "" ]; then 
  MW_AGENT_HOME=/opt/mw-agent
fi
export MW_AGENT_HOME

MW_AGENT_BINARY=mw-agent
if [ "${MW_AGENT_BINARY}" = "" ]; then 
  MW_AGENT_BINARY=mw-agent
fi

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

# Remote management (OpAMP) defaults. All three are exported so the package's
# postinst can render them into the agent config.
if [ "${MW_REMOTE_MANAGEMENT}" = "" ]; then
  MW_REMOTE_MANAGEMENT=false
fi
export MW_REMOTE_MANAGEMENT

# Remote management needs the mw-agent-opamp unit, which only packages from
# 2.0.0 on ship. With an older package the install would end with no agent
# unit enabled, so refuse before changing anything on the host.
version_lt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]
}
# "2.0.0~" sorts below every 2.0.0 build, pre-releases (2.0.0~rc1, 2.0.0-rc1)
# included, and above every 1.x.
if [ "${MW_REMOTE_MANAGEMENT}" = true ] && version_lt "${MW_VERSION#v}" "2.0.0~"; then
  if [ "${MW_VERSION_FROM_LOOKUP}" = true ] && [ "${MW_VERSION}" = "1.6.6" ]; then
    # get_latest_mw_agent_version falls back to 1.6.6 when GitHub can't be reached.
    log_error "Remote management (MW_REMOTE_MANAGEMENT=true) needs Middleware Agent 2.0.0 or later, but the latest version could not be looked up from GitHub (rate limit, or no access to api.github.com)."
    log_error "Set MW_VERSION explicitly (2.0.0 or later) and run the installer again. Nothing was installed and no service was changed."
  else
    log_error "Remote management (MW_REMOTE_MANAGEMENT=true) needs Middleware Agent 2.0.0 or later; this install would use version '${MW_VERSION}'."
    log_error "Set MW_VERSION to 2.0.0 or later, or install without MW_REMOTE_MANAGEMENT. Nothing was installed and no service was changed."
  fi
  exit 1
fi

if [ "${MW_AGENT_GROUP}" = "" ]; then
  MW_AGENT_GROUP=default
fi
export MW_AGENT_GROUP

# Derive the OpAMP server URL from MW_TARGET unless given explicitly:
# https://host[:port][/path] -> wss://host[:port]/v1/opamp (http:// -> ws://).
# The localhost fallback only applies when MW_TARGET itself is unset.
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

# A remotely managed host stays managed even if the OpAMP server can't be
# reached now: the agent runs its startup fallback config, so the host is
# monitored, and the supervisor keeps retrying until the server's config
# replaces it. (MW_OPAMP_SKIP_CHECK, for the handshake check this replaced, is
# still accepted and has no effect.)

# The 2.0.0 package ships two systemd units that Conflicts= each other:
# mw-agent (standalone) and mw-agent-opamp (remotely managed over OpAMP).
MW_AGENT_SERVICE=mw-agent
if [ "${MW_REMOTE_MANAGEMENT}" = true ]; then
  MW_AGENT_SERVICE=mw-agent-opamp
fi

if [ -n "${MW_API_URL_FOR_SYNTHETIC_MONITORING}" ]; then
  export MW_API_URL_FOR_SYNTHETIC_MONITORING
fi

if [ -n "${MW_AGENT_FEATURES_SYNTHETIC_MONITORING}" ]; then
  export MW_AGENT_FEATURES_SYNTHETIC_MONITORING
fi

# Cloud network monitoring and eBPF APM: the obi receiver inside mw-agent (2.0.1+).
# The eBPF preflight check below warns on hosts that can't run them.
if [ -n "${MW_AGENT_FEATURES_CLOUD_NETWORK_MONITORING}" ]; then
  export MW_AGENT_FEATURES_CLOUD_NETWORK_MONITORING
fi

if [ -n "${MW_AGENT_FEATURES_EBPF_APM}" ]; then
  export MW_AGENT_FEATURES_EBPF_APM
fi

# APM service auto-detection: off unless asked for, like the features above (the agent's
# own default is on).
if [ -z "${MW_AGENT_FEATURES_REPORT_SERVICES}" ]; then
  MW_AGENT_FEATURES_REPORT_SERVICES=false
fi
export MW_AGENT_FEATURES_REPORT_SERVICES

# OTel Injector: off unless asked for
if [ "${MW_ENABLE_INJECTOR}" = "" ]; then
  MW_ENABLE_INJECTOR=false
fi
export MW_ENABLE_INJECTOR

# Injector download source (version + repo are resolved together):
#   - User-pinned OTEL_INJECTOR_VERSION: fetched from the legacy
#     open-telemetry/opentelemetry-injector repo (packages up to v0.9.2 live there).
#   - No pin: prefer the latest stable release from opentelemetry-packaging;
#     while that repo has only a pre-release, fall back to the last known-good
#     stable (v0.9.2) from the legacy injector repo.
OTEL_INJECTOR_FALLBACK_VERSION="v0.9.2"
OTEL_INJECTOR_FALLBACK_REPO="open-telemetry/opentelemetry-injector"
if [ "${OTEL_INJECTOR_VERSION}" != "" ]; then
  OTEL_INJECTOR_REPO="open-telemetry/opentelemetry-injector"
else
  OTEL_INJECTOR_VERSION=$(get_latest_otel_injector_version)
  if [ -n "${OTEL_INJECTOR_VERSION}" ]; then
    OTEL_INJECTOR_REPO="open-telemetry/opentelemetry-packaging"
  else
    OTEL_INJECTOR_VERSION="${OTEL_INJECTOR_FALLBACK_VERSION}"
    OTEL_INJECTOR_REPO="${OTEL_INJECTOR_FALLBACK_REPO}"
  fi
fi
export OTEL_INJECTOR_VERSION
export OTEL_INJECTOR_REPO

# OBI Agent defaults
MW_ENABLE_OBI_REQUESTED="${MW_ENABLE_OBI}"
if [ "${MW_ENABLE_OBI}" = "" ]; then
  MW_ENABLE_OBI=true
fi
export MW_ENABLE_OBI

# From 2.0.1 on, mw-agent runs OBI itself (the obi receiver), so the standalone
# obi-agent service from install-obi.sh is installed only for older versions.
MW_OBI_EMBEDDED_SINCE="2.0.1"
MW_OBI_EMBEDDED=false
if ! version_lt "${MW_VERSION#v}" "${MW_OBI_EMBEDDED_SINCE}~"; then
  MW_OBI_EMBEDDED=true
fi

is_true() {
  case "$(echo "$1" | tr '[:upper:]' '[:lower:]')" in
    1|t|true) return 0 ;;
    *)        return 1 ;;
  esac
}

# Same RHEL detection as OBI's isRHELBased: /etc/os-release, or a RHEL kernel build.
is_rhel_based() {
  case "$(echo "${ID} ${ID_LIKE}" | tr '[:upper:]' '[:lower:]')" in
    *rhel*|*centos*|*rocky*|*alma*) return 0 ;;
  esac
  grep -qE '\.el[0-9]+(_[0-9]+)?\b|\(Red Hat [0-9]+\.[0-9]+\.[0-9]+-[0-9]+\)' /proc/version 2>/dev/null
}

# Checks that this host can run mw-agent's eBPF features (cloud network monitoring,
# eBPF APM). The kernel and BTF checks are the ones the obi receiver makes when it is
# created (CheckOSSupport in OBI's pkg/obi/os.go): if they fail, the receiver can't be
# created and the collector doesn't start while the receiver is in its config.
# Logs each failed check and returns non-zero if any failed.
ebpf_preflight_check() {
  local failed=0
  local kernel kernel_major kernel_minor kernel_num btf_found path lockdown

  kernel=$(uname -r)
  kernel_major=$(echo "$kernel" | cut -d. -f1)
  kernel_minor=$(echo "$kernel" | cut -d. -f2 | sed 's/[^0-9].*//')
  kernel_num=$(( kernel_major * 1000 + kernel_minor ))
  # OBI accepts 4.18 (not 4.19-5.7) on RHEL-based distributions, which backport the eBPF features.
  if [ "$kernel_num" -lt 5008 ] && ! { [ "$kernel_num" -eq 4018 ] && is_rhel_based; }; then
    log_warn "eBPF preflight: kernel ${kernel} is not supported (needs 5.8 or later, or 4.18 on RHEL-based distributions)."
    failed=1
  fi

  # Same locations as OBI's hasBTF (libbpf's vmlinux BTF search paths).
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

  # Lockdown in confidentiality mode stops eBPF programs from reading kernel memory,
  # so they fail to load.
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

skip_certificate_check=""
if [ "${MW_SKIP_CERTIFICATE_CHECK}" = "yes" ]; then 
  skip_certificate_check="--no-check-certificate"
fi

log_info "The host agent will monitor all '.log' files inside your /var/log directory recursively [/var/log/**/*.log]"

# Configures the Middleware yum repo, so the host can update mw-agent with
# yum/dnf, and installs mw-agent-${MW_VERSION} from it. Returns non-zero when
# that doesn't work (no yum/dnf, index broken or stale, version missing) so the
# caller can fall back to downloading the rpm directly.
install_from_yum_repo() {
  local pkg_manager
  if command_exists dnf; then
    pkg_manager=dnf
  elif command_exists yum; then
    pkg_manager=yum
  else
    log_info "Neither dnf nor yum is available; skipping the Middleware yum repository."
    return 1
  fi

  # gpgcheck=1: yum/dnf verifies each package against the Middleware key, which
  # it imports from gpgkey on first use. repo_gpgcheck=0: the repo metadata
  # isn't signed; the repo is served over HTTPS.
  # skip_if_unavailable=1: a broken or unreachable Middleware repo must not
  # break the host's other yum/dnf operations.
  # metadata_expire=300: new releases show up within five minutes.
  log_info "Configuring the Middleware yum repository..."
  if ! printf '%s\n' \
    '[middleware]' \
    'name=Middleware Agent' \
    "baseurl=https://yum.middleware.io/\$basearch" \
    'enabled=1' \
    'gpgcheck=1' \
    'repo_gpgcheck=0' \
    'gpgkey=https://apt.middleware.io/gpg-keys/mw-agent-apt-public.key' \
    'skip_if_unavailable=1' \
    'metadata_expire=300' | sudo tee /etc/yum.repos.d/middleware.repo > /dev/null; then
    return 1
  fi

  # Packages are signed from 2.0.3 on ("2.0.3~" sorts below every 2.0.3 build).
  # An older pinned version skips the check for this install only; the repo
  # keeps gpgcheck=1, so later updates are still verified.
  local gpg_opts=()
  if version_lt "${MW_VERSION#v}" "2.0.3~"; then
    log_warn "Middleware Agent ${MW_VERSION} packages are not signed; installing it without a signature check."
    gpg_opts=(--nogpgcheck)
  fi

  # Only the Middleware repo: mw-agent has no dependencies, and the host's
  # other repos then can't slow down or break the install.
  log_info "Installing Middleware Agent ${MW_VERSION} from the Middleware yum repository..."
  run_rpm_cmd_with_retry "$pkg_manager" install -y "${gpg_opts[@]}" --disablerepo='*' --enablerepo=middleware "mw-agent-${MW_VERSION#v}"
}

# Remove mw-agent if present
if rpm -q mw-agent &>/dev/null; then
  log_info "Removing existing Middleware Agent..."
  if ! run_rpm_cmd_with_retry rpm -e mw-agent; then
    log_error "Failed to remove existing Middleware Agent."
    exit 1
  fi
  log_ok "Existing agent removed."
fi

# Install the new package
if install_from_yum_repo; then
  log_ok "Installed Middleware Agent ${MW_VERSION} from the Middleware yum repository."
else
  log_warn "Could not install Middleware Agent ${MW_VERSION} from the Middleware yum repository; downloading ${RPM_FILE} directly instead."

  log_info "Downloading ${RPM_FILE} from yum.middleware.io..."
  curl -L -q -s -o "$RPM_FILE" yum.middleware.io/"$MW_DETECTED_ARCH"/Packages/"$RPM_FILE" $skip_certificate_check
  log_ok "Downloaded ${RPM_FILE}."

  # rpm -U doesn't require a signature, so check it here. Release 1 packages
  # are signed from 2.0.4 on (2.0.3 was signed as release 2).
  if version_lt "${MW_VERSION#v}" "2.0.4~"; then
    log_warn "${RPM_FILE} is not signed; installing it without a signature check."
  else
    log_info "Verifying the signature of ${RPM_FILE}..."
    # rpm --checksig fails on a bad signature or a missing key; the grep makes
    # sure a signature was checked at all ("rsa" on rpm 4.11, "signatures OK"
    # on 4.14 and later).
    if ! run_cmd rpm --import https://apt.middleware.io/gpg-keys/mw-agent-apt-public.key ||
      ! checksig=$(rpm --checksig "$RPM_FILE") ||
      ! grep -qiE 'signatures OK|rsa|dsa|pgp' <<<"$checksig"; then
      log_error "The signature of ${RPM_FILE} could not be verified with the Middleware key. Nothing was installed."
      exit 1
    fi
    log_ok "Signature verified."
  fi

  log_info "Installing Middleware Agent (${RPM_FILE})..."
  if ! run_rpm_cmd_with_retry rpm -U "$RPM_FILE"; then
    log_error "Failed to install Middleware Agent."
    exit 1
  fi
fi

sudo systemctl daemon-reload

# Adding mw-agent to PATH
if ! grep -q "/opt/mw-agent/bin" ~/.bashrc; then
  echo "export PATH=/opt/mw-agent/bin:$PATH" >> ~/.bashrc
  log_ok "Added /opt/mw-agent/bin to PATH in ~/.bashrc"
else
  log_info "/opt/mw-agent/bin is already in PATH."
fi

# Also add mw-agent bin to zshrc if exists
if [ -f "$HOME/.zshrc" ]; then
    if ! grep -q "/opt/mw-agent/bin" "$HOME/.zshrc"; then
        echo "export PATH=/opt/mw-agent/bin:$PATH" >> "$HOME/.zshrc"
        log_ok "Added /opt/mw-agent/bin to PATH in ~/.zshrc"
    fi
fi

# Only the chosen unit may come back after a reboot: the two Conflicts= each
# other, and with both enabled systemd picks one at random. Disabling a unit
# that doesn't exist (1.x packages have no mw-agent-opamp) is a no-op.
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
    sudo systemctl start "${MW_AGENT_SERVICE}"
    sudo systemctl restart "${MW_AGENT_SERVICE}"
    log_ok "${MW_AGENT_SERVICE} is running."
fi

log_ok "Middleware Agent installation completed successfully."

echo ""
echo "================================================================="
echo "  Middleware Agent v${MW_VERSION} (${MW_DETECTED_ARCH}) installed successfully"
echo "================================================================="
echo ""
echo "  Binary:        ${MW_AGENT_HOME}/bin/mw-agent"
echo "  Service:       ${MW_AGENT_SERVICE}"
if [ "${MW_REMOTE_MANAGEMENT}" = true ]; then
  echo "  Mode:          Remote management (OpAMP)"
  echo "  OpAMP server:  ${MW_OPAMP_SERVER_URL}"
  echo "  Agent group:   ${MW_AGENT_GROUP}"
fi
echo "  Log file:      ${LOG_FILE}"
echo ""
echo "  Useful commands:"
printf '    %-35s# Check service status\n' "systemctl status ${MW_AGENT_SERVICE}"
printf '    %-35s# Follow logs\n'          "journalctl -u ${MW_AGENT_SERVICE} -f"
printf '    %-35s# Restart\n'              "systemctl restart ${MW_AGENT_SERVICE}"
printf '    %-35s# Stop\n'                 "systemctl stop ${MW_AGENT_SERVICE}"
echo ""

# -------------------------------------------------------
# OTel Injector Installation
# -------------------------------------------------------
if [ "${MW_ENABLE_INJECTOR}" = true ]; then
  if ! (
    if [ -z "${OTEL_INJECTOR_VERSION}" ]; then
      log_error "Could not determine the OpenTelemetry Injector version to install."
      exit 1
    fi

    log_info "Installing OpenTelemetry Injector version ${OTEL_INJECTOR_VERSION}..."

    # Map uname -m arch to the arch string used in injector release filenames
    OTEL_INJECTOR_ARCH=""
    if [[ $MW_DETECTED_ARCH == "aarch64" || $MW_DETECTED_ARCH == "arm64" ]]; then
      OTEL_INJECTOR_ARCH="aarch64"
    elif [[ $MW_DETECTED_ARCH == "x86_64" ]]; then
      OTEL_INJECTOR_ARCH="x86_64"
    else
      log_warn "Unsupported architecture '${MW_DETECTED_ARCH}' for OTel Injector. Skipping."
      exit 1
    fi

    # Strip leading 'v' from version for the filename (e.g. v0.1.0 -> 0.1.0)
    OTEL_INJECTOR_VERSION_STRIPPED="${OTEL_INJECTOR_VERSION#v}"

    OTEL_INJECTOR_RPM="opentelemetry-injector-${OTEL_INJECTOR_VERSION_STRIPPED}-1.${OTEL_INJECTOR_ARCH}.rpm"
    OTEL_INJECTOR_URL="https://github.com/${OTEL_INJECTOR_REPO}/releases/download/${OTEL_INJECTOR_VERSION}/${OTEL_INJECTOR_RPM}"
    OTEL_INJECTOR_TMP="/tmp/${OTEL_INJECTOR_RPM}"

    log_info "Downloading ${OTEL_INJECTOR_URL}..."
    if ! curl -fSL -o "$OTEL_INJECTOR_TMP" "$OTEL_INJECTOR_URL"; then
      log_error "Failed to download OpenTelemetry Injector package."
      log_error "URL: ${OTEL_INJECTOR_URL}"
      rm -f "$OTEL_INJECTOR_TMP"
      exit 1
    fi
    log_ok "Downloaded ${OTEL_INJECTOR_RPM}."

    log_info "Installing OpenTelemetry Injector package..."
    if ! sudo rpm -U --replacepkgs "$OTEL_INJECTOR_TMP"; then
      log_error "Failed to install OpenTelemetry Injector package."
      rm -f "$OTEL_INJECTOR_TMP"
      exit 1
    fi

    rm -f "$OTEL_INJECTOR_TMP"

    log_ok "OpenTelemetry Injector ${OTEL_INJECTOR_VERSION} installed successfully."

    echo ""
    echo "================================================================="
    echo "  OpenTelemetry Injector ${OTEL_INJECTOR_VERSION} (${MW_DETECTED_ARCH}) installed successfully"
    echo "================================================================="
    echo ""
    echo "  Package:       ${OTEL_INJECTOR_RPM}"
    echo "  Version:       ${OTEL_INJECTOR_VERSION}"
    echo ""
  ); then
    log_warn "OpenTelemetry Injector installation did not complete; continuing without it. Core agent monitoring is unaffected."
  fi
else
  log_info "OTel Injector installation skipped (MW_ENABLE_INJECTOR=${MW_ENABLE_INJECTOR}). Set MW_ENABLE_INJECTOR=true to install it."
  echo ""
fi

# -------------------------------------------------------
# Middleware OTel extensions for Node.js
#
# Installs @middleware.io/otel-extensions next to the injector's Node.js
# agent. When it is present, mw-agent points Node.js services at its
# register, a drop-in for the upstream auto-instrumentations-node register
# that also records exception.stack_details (source code around each stack
# frame) and vcs.* attributes. It has no runtime dependencies of its own and
# uses the injector's @opentelemetry/sdk-node.
#
# Best-effort: on any failure services keep the upstream register.
# Opt out with MW_ENABLE_NODE_OTEL_EXTENSIONS=false. To pin another version,
# set both MW_NODE_OTEL_EXTENSIONS_VERSION and MW_NODE_OTEL_EXTENSIONS_SHA512
# (the tarball's SHA-512, hex).
# -------------------------------------------------------
MW_NODE_OTEL_EXTENSIONS_DEFAULT_VERSION="0.6.0"
MW_NODE_OTEL_EXTENSIONS_DEFAULT_SHA512="01391930ccf4ae009957e206c13dcc7bfd819dd03c8cac601979eb2025e579e367c5b17a886d56cb55b3e22617c8259143ee31b19541614732f298f1b66166f9"
OTEL_NODEJS_AGENT_DIR="/usr/lib/opentelemetry/nodejs"
if [ "${MW_ENABLE_NODE_OTEL_EXTENSIONS:-true}" = true ] && [ "${MW_ENABLE_INJECTOR}" = true ] && [ -d "${OTEL_NODEJS_AGENT_DIR}/node_modules/@opentelemetry/sdk-node" ]; then
  if ! (
    version="${MW_NODE_OTEL_EXTENSIONS_VERSION:-$MW_NODE_OTEL_EXTENSIONS_DEFAULT_VERSION}"
    sha512="${MW_NODE_OTEL_EXTENSIONS_SHA512:-}"
    if [ -z "$sha512" ]; then
      if [ "$version" != "$MW_NODE_OTEL_EXTENSIONS_DEFAULT_VERSION" ]; then
        log_error "MW_NODE_OTEL_EXTENSIONS_VERSION=${version} needs MW_NODE_OTEL_EXTENSIONS_SHA512 as well."
        exit 1
      fi
      sha512="$MW_NODE_OTEL_EXTENSIONS_DEFAULT_SHA512"
    fi

    url="https://registry.npmjs.org/@middleware.io/otel-extensions/-/otel-extensions-${version}.tgz"
    dest="${OTEL_NODEJS_AGENT_DIR}/node_modules/@middleware.io/otel-extensions"
    tmp=$(mktemp -d) || exit 1
    trap 'rm -rf "$tmp"' EXIT

    log_info "Installing @middleware.io/otel-extensions ${version} for Node.js..."
    if ! curl -fsSL -o "$tmp/otel-extensions.tgz" "$url"; then
      log_error "Failed to download ${url}"
      exit 1
    fi
    actual=$(sha512sum "$tmp/otel-extensions.tgz" | cut -d' ' -f1) || exit 1
    if [ "$actual" != "$sha512" ]; then
      log_error "Checksum mismatch for ${url}"
      exit 1
    fi
    tar -xzf "$tmp/otel-extensions.tgz" -C "$tmp" || exit 1
    if [ ! -f "$tmp/package/build/register.js" ]; then
      log_error "build/register.js not found in ${url}"
      exit 1
    fi

    sudo mkdir -p "$(dirname "$dest")" &&
      sudo rm -rf "${dest}.new" &&
      sudo cp -R "$tmp/package" "${dest}.new" &&
      sudo chown -R root:root "${dest}.new" &&
      sudo chmod -R u=rwX,go=rX "${dest}.new" &&
      sudo rm -rf "$dest" &&
      sudo mv "${dest}.new" "$dest" || exit 1
    log_ok "@middleware.io/otel-extensions ${version} installed at ${dest}."
  ); then
    log_warn "@middleware.io/otel-extensions was not installed; Node.js services use the upstream OpenTelemetry register."
  fi
fi

# -------------------------------------------------------
# OBI Agent Installation
# -------------------------------------------------------
if [ "${MW_OBI_EMBEDDED}" = true ]; then
  log_info "Standalone OBI Agent not installed: Middleware Agent ${MW_VERSION} runs OBI itself (MW_AGENT_FEATURES_CLOUD_NETWORK_MONITORING, MW_AGENT_FEATURES_EBPF_APM)."
  if [ -n "${MW_ENABLE_OBI_REQUESTED}" ]; then
    log_info "MW_ENABLE_OBI=${MW_ENABLE_OBI_REQUESTED} has no effect from Middleware Agent ${MW_OBI_EMBEDDED_SINCE} on."
  fi
  if [ -f /etc/systemd/system/obi-agent.service ]; then
    log_warn "A standalone obi-agent service from an earlier install is still on this host and may send the same data as mw-agent's eBPF features. Remove it with:"
    log_warn "  sudo bash -c \"\$(curl -fsSL https://install.middleware.io/scripts/install-obi.sh)\" -- --uninstall"
  fi
elif [ "${MW_ENABLE_OBI}" = true ]; then
  log_info "Installing OBI Agent..."
  echo ""
  if ! run_cmd bash -c "$(curl -fsSL https://install.middleware.io/scripts/install-obi.sh)"; then
    DETECTED_KERNEL="$(uname -r)"
    log_warn "OBI Agent installation did not complete — detected kernel ${DETECTED_KERNEL} does not meet OBI's minimum requirement (5.8+, or 4.18+ on RHEL/CentOS). Continuing without it. Core mw-agent and OTel Injector monitoring are unaffected. See https://opentelemetry.io/docs/zero-code/obi/ for OBI kernel requirements."
  fi
else
  log_info "OBI Agent installation skipped (MW_ENABLE_OBI=${MW_ENABLE_OBI})."
fi
