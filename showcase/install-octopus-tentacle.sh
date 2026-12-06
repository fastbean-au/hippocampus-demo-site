#!/usr/bin/env bash
#
# install-octopus-tentacle.sh - install an Octopus Deploy Polling Tentacle on the showcase host and
# register it as a deployment target, or (--uninstall) deregister and remove it again.
#
# Octopus runs the existing showcase/deploy-*.sh scripts through this Tentacle; it does not replace
# them. A POLLING Tentacle connects out to the Octopus server, so the host needs no new inbound port:
# what is exposed stays 80, 443 and 22.
#
# This is deliberately NOT a flag on install-ubuntu.sh. A re-run of that script stops and restarts the
# whole stack to apply its configuration, so adding the Tentacle there would cost a full bounce. This
# script touches nothing but the Tentacle, and running it again is safe: a Tentacle that is already
# registered is left as it is (pass --reregister to register it again).
#
# THE API KEY is read from $OCTOPUS_API_KEY or from --api-key-file, never from a flag value, so it is
# not left in shell history. It is only needed to register (and to deregister): after that, Octopus
# and the Tentacle trust each other by certificate. Use a key for a service account that can only
# manage machines, and give it a short expiry. Tentacle itself takes the key as a command-line
# argument, so it is visible in the process table for the second or so that registration takes.
#
# The Tentacle runs as root (the Tentacle default for a systemd service). Every deploy script it runs
# needs root, and so does git on the host checkout. Those scripts unset INVOCATION_ID
# (showcase/unit-cgroup.sh), so containers they start get conmon scopes of their own rather than
# living in the Tentacle unit's cgroup. That matters because the unit Tentacle writes
# (octopus-tentacle.service) keeps systemd's default KillMode=control-group: restarting the Tentacle,
# which a Tentacle upgrade does, kills everything left in that cgroup, including a deploy script
# part-way through. Check it after the first deploy: restart the Tentacle and confirm every conmon
# is still alive. Never upgrade the Tentacle while a deploy is running.
#
# ARCHITECTURE: the Octopus apt repository serves amd64 and arm64, so this works on both.
#
# Usage (run as root):
#
#   OCTOPUS_API_KEY=API-... sudo -E ./showcase/install-octopus-tentacle.sh \
#     --server https://example.octopus.app --name oci-showcase
#
#   OCTOPUS_API_KEY=API-... sudo -E ./showcase/install-octopus-tentacle.sh \
#     --server https://example.octopus.app --uninstall
#
# Options:
#   --server <url>           The Octopus server, e.g. https://example.octopus.app. Required.
#   --api-key-file <path>    Read the API key from this file instead of $OCTOPUS_API_KEY.
#   --space <name>           The space to register in. Default: Default.
#   --environment <name>     The environment to add the target to. Default: Production.
#   --role <name>            The target role (target tag). Default: showcase.
#   --name <name>            The machine name in Octopus. Default: this host's name.
#   --polling-address <url>  Where the Tentacle polls. Default: for an Octopus Cloud server
#                            (*.octopus.app), https://polling.<host> on port 443; for any other
#                            server, the server's own host on port 10943.
#   --reregister             Register again even if this Tentacle already trusts a server. Uses
#                            --force, so a machine of the same name in Octopus is replaced.
#   --uninstall              Deregister from the server, then remove the service, the instance and
#                            the package. The API key is needed to deregister; without one the
#                            machine must be deleted in the Octopus portal by hand.
#   -h, --help               Show this help and exit.
#
set -euo pipefail

TENTACLE="/opt/octopus/tentacle/Tentacle"
# The instance name is also the systemd unit's name (octopus-tentacle.service), so it must not read
# like the stack's own unit, hippocampus-showcase.service.
INSTANCE="octopus-tentacle"
CONFIG_FILE="/etc/octopus/${INSTANCE}/tentacle-${INSTANCE}.config"
APP_DIR="/var/lib/octopus/Applications"
KEYRING="/etc/apt/keyrings/octopus.gpg"
APT_LIST="/etc/apt/sources.list.d/octopus.list"

SERVER=""
API_KEY_FILE=""
SPACE="Default"
ENVIRONMENT="Production"
ROLE="showcase"
MACHINE_NAME="$(hostname)"
POLLING_ADDRESS=""
REREGISTER=0
UNINSTALL=0

die() {
  echo "ERROR: $*" >&2

  exit 1
}

usage() {
  # Print the leading comment block (the lines between the shebang and `set -euo pipefail`) as help,
  # stopping at the first line that is not a comment, so the help cannot drift from the block.
  awk 'NR > 2 { if (!/^#/) exit; print }' "$0" | sed 's/^# \{0,1\}//'
}

# read_api_key - put the API key in API_KEY, from --api-key-file or $OCTOPUS_API_KEY. Leaves it empty
# when neither is set; the caller decides whether that is fatal. Never prints the key.
API_KEY=""
read_api_key() {
  if [[ -n "${API_KEY_FILE}" ]]; then
    [[ -r "${API_KEY_FILE}" ]] || die "cannot read --api-key-file ${API_KEY_FILE}."

    API_KEY="$(tr -d ' \n\r' <"${API_KEY_FILE}")"
  else
    API_KEY="${OCTOPUS_API_KEY:-}"
  fi

  if [[ -n "${API_KEY}" && ! "${API_KEY}" =~ ^API-[A-Za-z0-9]+$ ]]; then
    die "the API key does not look like an Octopus API key (API-...)."
  fi

  return 0
}

# server_host - print the host part of --server (no scheme, port or path).
server_host() {
  local host="${SERVER#*://}"

  host="${host%%/*}"

  echo "${host%%:*}"
}

# instance_exists - succeed when Tentacle's own instance registry lists the instance. Asks Tentacle
# rather than testing for the config file: delete-instance (and so --uninstall) leaves the file
# behind, and a file-based check then skips creating an instance Tentacle no longer knows.
instance_exists() {
  "${TENTACLE}" list-instances --format json 2>/dev/null |
    python3 -c '
import json, sys

names = [instance["InstanceName"] for instance in json.load(sys.stdin)]
sys.exit(0 if sys.argv[1] in names else 1)
' "${INSTANCE}"
}

# is_registered - succeed when the instance exists and trusts at least one Octopus server.
is_registered() {
  instance_exists || return 1

  "${TENTACLE}" show-configuration --instance "${INSTANCE}" 2>/dev/null |
    python3 -c '
import json, sys

servers = json.load(sys.stdin)["Tentacle"]["Communication"]["TrustedOctopusServers"]
sys.exit(0 if servers else 1)
'
}

install_package() {
  if [[ -x "${TENTACLE}" ]]; then
    echo "==> Tentacle already installed ($("${TENTACLE}" version))"

    return 0
  fi

  echo "==> Adding the Octopus apt repository and installing Tentacle"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y --no-install-recommends gnupg curl ca-certificates python3
  install -m 0755 -d "$(dirname "${KEYRING}")"
  curl -fsSL https://apt.octopus.com/public.key | gpg --dearmor --yes -o "${KEYRING}"
  chmod a+r "${KEYRING}"
  echo "deb [arch=$(dpkg --print-architecture) signed-by=${KEYRING}] https://apt.octopus.com/ stable main" \
    >"${APT_LIST}"
  apt-get update -y
  apt-get install -y tentacle

  echo "==> Installed Tentacle $("${TENTACLE}" version)"
}

configure_instance() {
  if instance_exists; then
    echo "==> Instance ${INSTANCE} already exists (${CONFIG_FILE})"
  else
    echo "==> Creating instance ${INSTANCE}"
    "${TENTACLE}" create-instance --instance "${INSTANCE}" --config "${CONFIG_FILE}"
  fi

  "${TENTACLE}" new-certificate --instance "${INSTANCE}" --if-blank
  install -d -m 0750 "${APP_DIR}"
  "${TENTACLE}" configure --instance "${INSTANCE}" --noListen True --app "${APP_DIR}"
}

register() {
  local host comms_args=()

  host="$(server_host)"

  if [[ -n "${POLLING_ADDRESS}" ]]; then
    comms_args=(--server-comms-address "${POLLING_ADDRESS}")
  elif [[ "${host}" == *.octopus.app ]]; then
    comms_args=(--server-comms-address "https://polling.${host}")
  else
    comms_args=(--server-comms-port 10943)
  fi

  echo "==> Registering ${MACHINE_NAME} with ${SERVER} (space ${SPACE}, environment ${ENVIRONMENT}," \
    "role ${ROLE}, polling via ${comms_args[*]})"

  # --reset-trust only here, so a re-run that skips registration keeps the server it already trusts.
  "${TENTACLE}" configure --instance "${INSTANCE}" --reset-trust
  "${TENTACLE}" register-with \
    --instance "${INSTANCE}" \
    --server "${SERVER}" \
    --apiKey "${API_KEY}" \
    --space "${SPACE}" \
    --name "${MACHINE_NAME}" \
    --env "${ENVIRONMENT}" \
    --role "${ROLE}" \
    --comms-style TentacleActive \
    "${comms_args[@]}" \
    --force
}

start_service() {
  echo "==> Installing and starting the Tentacle service"
  # Tentacle's privilege check needs a sudo binary on the host: even as root, without one it prints
  # "Requires elevated privileges" and exits 1. Ubuntu ships sudo; a stripped image may not.
  "${TENTACLE}" service --instance "${INSTANCE}" --install --start ||
    die "installing the Tentacle service failed (is sudo installed? Tentacle checks for it)."

  systemctl is-active --quiet "${INSTANCE}.service" ||
    die "${INSTANCE}.service is not active after the install; see journalctl -u ${INSTANCE}."
}

uninstall() {
  if [[ ! -x "${TENTACLE}" ]]; then
    echo "==> Tentacle is not installed; nothing to do"

    return 0
  fi

  if instance_exists; then
    if [[ -n "${API_KEY}" ]]; then
      echo "==> Deregistering from ${SERVER}"
      "${TENTACLE}" deregister-from --instance "${INSTANCE}" --server "${SERVER}" \
        --apiKey "${API_KEY}" --space "${SPACE}" ||
        echo "WARNING: deregistration failed; delete the machine in the Octopus portal." >&2
    else
      echo "WARNING: no API key; delete the machine ${MACHINE_NAME} in the Octopus portal." >&2
    fi

    echo "==> Removing the service and the instance"
    "${TENTACLE}" service --instance "${INSTANCE}" --stop --uninstall || true
    "${TENTACLE}" delete-instance --instance "${INSTANCE}"
  fi

  # delete-instance only unlists the instance. Its config (with the trusted server), certificate and
  # encryption key stay, and a later create-instance at the same path picks them up again, so a
  # reinstall would believe it was still registered with a server that has just forgotten it.
  echo "==> Removing the instance's configuration, keys and application directory"
  rm -rf "$(dirname "${CONFIG_FILE}")" "/var/lib/octopus/tentacle/${INSTANCE}" "${APP_DIR}"

  echo "==> Removing the package and the apt repository"
  apt-get remove -y tentacle
  rm -f "${APT_LIST}" "${KEYRING}"

  echo "==> Done."
}

while [[ $# -gt 0 ]]; do
  case "$1" in

    --server)
      SERVER="${2:-}"
      shift 2
      ;;

    --api-key-file)
      API_KEY_FILE="${2:-}"
      shift 2
      ;;

    --space)
      SPACE="${2:-}"
      shift 2
      ;;

    --environment)
      ENVIRONMENT="${2:-}"
      shift 2
      ;;

    --role)
      ROLE="${2:-}"
      shift 2
      ;;

    --name)
      MACHINE_NAME="${2:-}"
      shift 2
      ;;

    --polling-address)
      POLLING_ADDRESS="${2:-}"
      shift 2
      ;;

    --reregister)
      REREGISTER=1
      shift
      ;;

    --uninstall)
      UNINSTALL=1
      shift
      ;;

    -h | --help)
      usage

      exit 0
      ;;

    *)
      die "unknown option: $1 (try --help)"
      ;;

  esac
done

[[ $EUID -eq 0 ]] || die "run as root (e.g. with sudo -E, so \$OCTOPUS_API_KEY survives)."
[[ "${SERVER}" =~ ^https?://[^/]+ ]] || die "--server must be a URL such as https://example.octopus.app."

read_api_key

if [[ "${UNINSTALL}" -eq 1 ]]; then
  uninstall

  exit 0
fi

install_package
configure_instance

if is_registered && [[ "${REREGISTER}" -eq 0 ]]; then
  echo "==> Already registered; leaving the registration alone (pass --reregister to redo it)"
else
  [[ -n "${API_KEY}" ]] || die "registering needs an API key: set OCTOPUS_API_KEY or --api-key-file."

  register
fi

start_service

cat <<EOF

==> Done.

The Tentacle polls ${SERVER} and should show as healthy under Infrastructure > Deployment Targets
within a minute. Before the first real deploy, prove it cannot strand containers (TODO 215):

  1. Run a script step: sudo ./showcase/deploy-servers.sh --dry-run
     (unit-cgroup.sh should report unsetting INVOCATION_ID)
  2. Run a script step: sudo ./showcase/deploy-servers.sh --yes config-builder
  3. On the host: systemctl restart ${INSTANCE}
  4. Check the config-builder container's conmon is still alive.

The API key is no longer needed; revoke it if it was made only for this registration.
EOF
