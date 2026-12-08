#!/bin/bash
#
# Offline installer for the Middleware Agent (mw-agent) on RHEL, CentOS, Rocky,
# Alma, Amazon Linux and other RPM-based distributions.
#
# Same result as scripts/rpm-install.sh, but makes no network calls: no yum
# repository, no GPG key download, no GitHub version lookup and no install
# tracking. It installs a mw-agent RPM downloaded on another machine.
#
# ─── On a machine WITH internet ───────────────────────────────────────────────
#   V=2.0.3; REL=2; ARCH=x86_64   # ARCH: x86_64 or aarch64 (`uname -m` on the target)
#   curl -fLO "https://yum.middleware.io/${ARCH}/Packages/mw-agent-${V}-${REL}.${ARCH}.rpm"
#   Copy the .rpm and this script to the same folder on the target.
#   (One host, no redirects: easy to allowlist.)
#
# ─── On the target (no internet), as root ─────────────────────────────────────
#   MW_API_KEY=<key> MW_TARGET=https://<uid>.middleware.io:443 \
#     bash rpm-install-offline.sh ./mw-agent-2.0.3-2.x86_64.rpm
#
# If no path is given, the first mw-agent-*.rpm in the current directory is used.
# An existing mw-agent is removed first, so the configuration is written fresh
# from the MW_* variables (MW_HOST_TAGS, MW_REMOTE_MANAGEMENT, ... are read by
# the package's own post-install script).
#
# Offline-only options:
#   MW_FETCH_ACCOUNT_OTEL_CONFIG
#                       Default here: false. The collector runs from the local
#                       /etc/mw-agent/otel-config.yaml (seeded from the package's
#                       otel-fallback.yaml) instead of waiting for the account
#                       config from Middleware, which never arrives offline. Set
#                       true if the host can reach Middleware.
#   MW_HTTPS_PROXY      Proxy the agent uses to reach MW_TARGET, e.g.
#                       http://proxy.internal:3128. Written to a systemd drop-in.
#   MW_NO_PROXY         Hosts that bypass the proxy (default: localhost,127.0.0.1,::1).
#   MW_RPM_SHA256       Expected SHA256 of the .rpm; the install stops if it differs.
#
# Note: the host still needs a route to MW_TARGET (directly, through
# MW_HTTPS_PROXY, or to an internal gateway) for data to reach Middleware.
set -euo pipefail

MW_API_KEY="${MW_API_KEY:-}"
MW_TARGET="${MW_TARGET:-}"
MW_REMOTE_MANAGEMENT="${MW_REMOTE_MANAGEMENT:-false}"
MW_AGENT_FEATURES_REPORT_SERVICES="${MW_AGENT_FEATURES_REPORT_SERVICES:-false}"
MW_AUTO_START="${MW_AUTO_START:-true}"
# Offline, the agent can't fetch the account's OTel config from Middleware and
# would never start its collector. Run it from a local config instead
# (/etc/mw-agent/otel-config.yaml, seeded from the package's otel-fallback.yaml).
# Set MW_FETCH_ACCOUNT_OTEL_CONFIG=true if the host can reach Middleware.
MW_FETCH_ACCOUNT_OTEL_CONFIG="${MW_FETCH_ACCOUNT_OTEL_CONFIG:-false}"

if [ -z "${MW_API_KEY}" ] || [ -z "${MW_TARGET}" ]; then
  echo "[ERROR] MW_API_KEY and MW_TARGET are required." >&2
  exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "[ERROR] Run as root (sudo)." >&2
  exit 1
fi

RPM_FILE="${1:-}"
if [ -z "${RPM_FILE}" ]; then
  for f in mw-agent-*.rpm; do
    if [ -f "$f" ]; then RPM_FILE="$f"; break; fi
  done
fi
if [ -z "${RPM_FILE}" ] || [ ! -f "${RPM_FILE}" ]; then
  echo "[ERROR] mw-agent RPM not found. Pass its path as the first argument." >&2
  exit 1
fi

if [ -n "${MW_RPM_SHA256:-}" ]; then
  ACTUAL_SHA="$(sha256sum "${RPM_FILE}" | awk '{print $1}')"
  if [ "${ACTUAL_SHA}" != "${MW_RPM_SHA256}" ]; then
    echo "[ERROR] Checksum mismatch for ${RPM_FILE}: expected ${MW_RPM_SHA256}, got ${ACTUAL_SHA}." >&2
    exit 1
  fi
  echo "[OK]    Checksum verified (${ACTUAL_SHA})."
fi

# The RPM must match this host's CPU architecture.
HOST_ARCH="$(uname -m)"
RPM_NAME="$(rpm -qp --queryformat '%{NAME}' "${RPM_FILE}" 2>/dev/null || true)"
RPM_ARCH="$(rpm -qp --queryformat '%{ARCH}' "${RPM_FILE}" 2>/dev/null || true)"
RPM_VERSION="$(rpm -qp --queryformat '%{VERSION}' "${RPM_FILE}" 2>/dev/null || true)"
if [ -z "${RPM_NAME}" ]; then
  echo "[ERROR] Can't read ${RPM_FILE} as an RPM package. Is the download complete?" >&2
  exit 1
fi
if [ "${RPM_NAME}" != "mw-agent" ]; then
  echo "[ERROR] ${RPM_FILE} is the package '${RPM_NAME}', not mw-agent." >&2
  exit 1
fi
if [ "${RPM_ARCH}" != "${HOST_ARCH}" ]; then
  echo "[ERROR] RPM is ${RPM_ARCH}, but this host is ${HOST_ARCH}." >&2
  exit 1
fi

# The RPM's post-install script renders the agent config from these variables.
export MW_API_KEY MW_TARGET MW_REMOTE_MANAGEMENT MW_AGENT_FEATURES_REPORT_SERVICES MW_AUTO_START MW_FETCH_ACCOUNT_OTEL_CONFIG
export MW_AGENT_HOME=/opt/mw-agent

if [ "${MW_REMOTE_MANAGEMENT}" = true ]; then
  # Remote management (the mw-agent-opamp service) exists from 2.0.0.
  if [ "$(printf '%s\n' "2.0.0" "${RPM_VERSION}" | sort -V | head -n1)" != "2.0.0" ]; then
    echo "[ERROR] Remote management (MW_REMOTE_MANAGEMENT=true) needs Middleware Agent 2.0.0 or later; ${RPM_FILE} is ${RPM_VERSION}." >&2
    echo "        Use a 2.0.0+ package, or install without MW_REMOTE_MANAGEMENT. Nothing was changed." >&2
    exit 1
  fi
  MW_AGENT_SERVICE=mw-agent-opamp
  export MW_AGENT_GROUP="${MW_AGENT_GROUP:-default}"
  opamp_host="${MW_TARGET#*://}"; opamp_host="${opamp_host%%/*}"
  case "${MW_TARGET}" in
    http://*) opamp_scheme=ws ;;
    *)        opamp_scheme=wss ;;
  esac
  export MW_OPAMP_SERVER_URL="${MW_OPAMP_SERVER_URL:-${opamp_scheme}://${opamp_host}/v1/opamp}"
else
  MW_AGENT_SERVICE=mw-agent
fi

# Check the package can be installed before removing the current agent, so a
# bad package (missing dependency, conflict) doesn't leave the host without one.
if ! rpm -U --test --replacepkgs --oldpackage "${RPM_FILE}"; then
  echo "[ERROR] ${RPM_FILE} can't be installed on this host (see above). Nothing was changed." >&2
  exit 1
fi

# Proxy as a systemd drop-in (the package rewrites /etc/mw-agent/mw-agent.env on
# every install). Written first so the post-install start already uses it.
if [ -n "${MW_HTTPS_PROXY:-}" ]; then
  MW_NO_PROXY="${MW_NO_PROXY:-localhost,127.0.0.1,::1}"
  for unit in mw-agent mw-agent-opamp; do
    mkdir -p "/etc/systemd/system/${unit}.service.d"
    printf '[Service]\nEnvironment="HTTPS_PROXY=%s"\nEnvironment="HTTP_PROXY=%s"\nEnvironment="NO_PROXY=%s"\n' \
      "${MW_HTTPS_PROXY}" "${MW_HTTPS_PROXY}" "${MW_NO_PROXY}" > "/etc/systemd/system/${unit}.service.d/proxy.conf"
  done
  systemctl daemon-reload
  echo "[OK]    Proxy ${MW_HTTPS_PROXY} configured (NO_PROXY=${MW_NO_PROXY})."
else
  # Re-running without MW_HTTPS_PROXY removes a proxy set by an earlier run.
  removed_proxy=false
  for unit in mw-agent mw-agent-opamp; do
    if [ -f "/etc/systemd/system/${unit}.service.d/proxy.conf" ]; then
      rm -f "/etc/systemd/system/${unit}.service.d/proxy.conf"
      removed_proxy=true
    fi
  done
  if [ "${removed_proxy}" = true ]; then
    systemctl daemon-reload
    echo "[INFO]  Removed the proxy set by an earlier install (MW_HTTPS_PROXY is not set)."
  fi
fi

if rpm -q mw-agent &>/dev/null; then
  echo "[INFO]  Removing existing mw-agent..."
  rpm -e mw-agent
fi

echo "[INFO]  Installing ${RPM_FILE}..."
if ! rpm -U "${RPM_FILE}"; then
  echo "[ERROR] Installing ${RPM_FILE} failed (see above). The previous mw-agent was already removed:" >&2
  echo "        fix the cause and re-run this script, or reinstall the previous package." >&2
  exit 1
fi

systemctl daemon-reload

# Local collector config (standalone mode). otel-config.yaml.sample is out of
# date for 2.x (old component names such as 'filelog') and fails to load; the
# package's otel-fallback.yaml matches the binary.
if [ "${MW_REMOTE_MANAGEMENT}" != true ] && [ "${MW_FETCH_ACCOUNT_OTEL_CONFIG}" = false ]; then
  AGENT_CONFIG=/etc/mw-agent/agent-config.yaml
  if grep -q "^fetch-account-otel-config:" "${AGENT_CONFIG}"; then
    sed -i "s|^fetch-account-otel-config:.*|fetch-account-otel-config: false|" "${AGENT_CONFIG}"
  else
    echo "fetch-account-otel-config: false" >> "${AGENT_CONFIG}"
  fi
  if [ ! -f /etc/mw-agent/otel-config.yaml ]; then
    if [ ! -f /etc/mw-agent/otel-fallback.yaml ]; then
      echo "[ERROR] /etc/mw-agent/otel-fallback.yaml is not in this package; provide /etc/mw-agent/otel-config.yaml yourself." >&2
      exit 1
    fi
    cp /etc/mw-agent/otel-fallback.yaml /etc/mw-agent/otel-config.yaml
    chown mw-agent:mw-agent /etc/mw-agent/otel-config.yaml 2>/dev/null || true
    chmod 644 /etc/mw-agent/otel-config.yaml
  fi
  echo "[OK]    Using local collector config /etc/mw-agent/otel-config.yaml (fetch-account-otel-config: false)"
fi

if [ "${MW_REMOTE_MANAGEMENT}" = true ]; then
  systemctl disable mw-agent >/dev/null 2>&1 || true
else
  systemctl disable mw-agent-opamp >/dev/null 2>&1 || true
fi
systemctl enable "${MW_AGENT_SERVICE}"

if [ "${MW_AUTO_START}" = true ]; then
  systemctl restart "${MW_AGENT_SERVICE}"
  sleep 3
  if systemctl is-active --quiet "${MW_AGENT_SERVICE}"; then
    echo "[OK]    ${MW_AGENT_SERVICE} is running."
  else
    echo "[ERROR] ${MW_AGENT_SERVICE} did not stay up. Check: journalctl -u ${MW_AGENT_SERVICE} -n 50" >&2
  fi
  # The collector starts a few seconds after the service; check its OTLP port.
  collector_up=false
  for _ in $(seq 1 20); do
    if timeout 2 bash -c "</dev/tcp/127.0.0.1/${MW_AGENT_HTTP_PORT:-9320}" 2>/dev/null; then
      collector_up=true
      break
    fi
    sleep 2
  done
  if [ "${collector_up}" = true ]; then
    echo "[OK]    Collector is up: OTLP/HTTP listening on port ${MW_AGENT_HTTP_PORT:-9320}."
  else
    echo "[WARN]  Collector is not listening on port ${MW_AGENT_HTTP_PORT:-9320} yet. Check: journalctl -u ${MW_AGENT_SERVICE} -n 50" >&2
  fi
fi

# Installing works offline; sending data needs a route to MW_TARGET (warn only).
if [ -z "${MW_HTTPS_PROXY:-}" ]; then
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
  if timeout 5 bash -c "</dev/tcp/${target_host}/${target_port}" 2>/dev/null; then
    echo "[OK]    MW_TARGET ${target_host}:${target_port} is reachable from this host."
  else
    echo "[WARN]  Can't reach MW_TARGET ${target_host}:${target_port} from this host. The agent is installed," >&2
    echo "        but no data will reach Middleware until it can: open egress to ${target_host}:${target_port}," >&2
    echo "        or re-run with MW_HTTPS_PROXY=http://<proxy>:<port>." >&2
  fi
fi

# $PATH must be written to .bashrc literally, so single quotes are intended.
# shellcheck disable=SC2016
grep -q "/opt/mw-agent/bin" /root/.bashrc 2>/dev/null || echo 'export PATH=/opt/mw-agent/bin:$PATH' >> /root/.bashrc

echo ""
echo "[OK]    Middleware Agent installed: $(rpm -q mw-agent)"
echo "        Service:  ${MW_AGENT_SERVICE}"
echo "        Status:   systemctl status ${MW_AGENT_SERVICE}"
echo "        Logs:     journalctl -u ${MW_AGENT_SERVICE} -f"
echo "        Config:   /etc/mw-agent/"
