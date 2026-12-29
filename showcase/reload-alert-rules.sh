#!/usr/bin/env bash
#
# reload-alert-rules.sh - have the showcase's Grafana re-read its alert rules from
# showcase/observability/alerting/, with no restart, after a `git pull` has changed them.
#
# WHY THIS EXISTS: Grafana reads its provisioned alert rules once, at startup. Before 2026-12-30 the
# two rule files were bind-mounted one by one, and a file bind mount is pinned to the inode it found
# when the container started. `git pull` replaces a file rather than rewriting it, so the container
# went on reading the old rules: a HippocampusStoreGrowing fix sat on the host for days while Grafana
# still evaluated, and the watchdog still reported, the rule it replaced. Only a restart of otel-lgtm
# picked it up, and that restart wipes Prometheus' history (it lives in the container's writable
# layer), so every rule with a `for:` started its wait again.
#
# The rules directory is now mounted whole, so the container sees a pulled file at once. This script
# is the other half: it
#
#   1. proves the container's copy of every rule file matches the host's (a mismatch means the mount
#      is still pinned to an old file - recreate otel-lgtm; a reload would only re-read the old rules);
#   2. asks Grafana to reload its alerting provisioning, through its admin API, using the password
#      install-ubuntu.sh recorded in the unit's env file;
#   3. records what it loaded, so a later run with nothing new does nothing. That matters because the
#      Octopus preflight runs this on every deployment, and a needless reload could restart the
#      `for:` wait of a rule that was about to fire.
#
# Exit status: 0 when the rules Grafana holds are the ones on disk (reloaded, or already current, or
# otel-lgtm not running - it reads the current files when it starts); 1 when it could not get there.
#
# Run as root - the showcase containers live under root podman:
#   sudo ./showcase/reload-alert-rules.sh            # reload if the rules changed since the last one
#   sudo ./showcase/reload-alert-rules.sh --force    # reload anyway
#
# Override the env file location if it is not the install default:
#   sudo SHOWCASE_ENV=/path/to/showcase.env ./showcase/reload-alert-rules.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RULES_DIR="${SCRIPT_DIR}/observability/alerting"
CONTAINER="showcase_otel-lgtm_1"
CONTAINER_RULES_DIR="/otel-lgtm/grafana/conf/provisioning/alerting"
SHOWCASE_ENV="${SHOWCASE_ENV:-/etc/hippocampus-showcase/showcase.env}"
# The sha256 of the rule files as they stood at the last successful reload, beside the realm's
# equivalent record.
STAMP_FILE="$(dirname "${SHOWCASE_ENV}")/alert-rules-reloaded.sha256"
FORCE=0

die() {
  echo "reload-alert-rules: ERROR - $*" >&2

  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in

    --force)
      FORCE=1
      shift
      ;;

    -h | --help)
      sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"

      exit 0
      ;;

    *)
      die "unknown argument: $1"
      ;;

  esac
done

[[ ${EUID} -eq 0 ]] || die "run as root: the showcase containers live under root podman."
[[ -d "${RULES_DIR}" ]] || die "expected the rules directory at ${RULES_DIR}."

if [[ "$(podman inspect --format '{{.State.Running}}' "${CONTAINER}" 2>/dev/null || true)" != "true" ]]; then
  echo "reload-alert-rules: ${CONTAINER} is not running; it reads the current rules when it starts"

  exit 0
fi

# 1. The container must see exactly the host's files, by name and by content. Computing both sides
# as one `sha256sum` listing compares the two sets as well as each file.
host_sums="$(cd "${RULES_DIR}" && sha256sum -- *.yaml)"
container_sums="$(podman exec -w "${CONTAINER_RULES_DIR}" "${CONTAINER}" sh -c 'sha256sum -- *.yaml' 2>/dev/null)" ||
  die "could not read the rule files inside ${CONTAINER}."

if [[ "${host_sums}" != "${container_sums}" ]]; then
  echo "reload-alert-rules: host:" >&2
  echo "${host_sums}" >&2
  echo "reload-alert-rules: ${CONTAINER}:" >&2
  echo "${container_sums}" >&2

  die "${CONTAINER} does not see the host's rule files. Its mount is pinned to old files (a file
mount, or one created before a compose edit); a reload would re-read the old rules. Recreate
otel-lgtm, which is a full-stack bounce while the compose file differs from the running containers'."
fi

current_stamp="$(sha256sum <<<"${host_sums}" | awk '{print $1}')"

if [[ ${FORCE} -eq 0 && -f "${STAMP_FILE}" && "$(cat "${STAMP_FILE}")" == "${current_stamp}" ]]; then
  echo "reload-alert-rules: the rules are unchanged since the last reload; nothing to do"

  exit 0
fi

# 2. The reload. The password reaches curl on stdin, as a config line, so it is never in argv (where
# `ps` and any log of the command would show it).
[[ -r "${SHOWCASE_ENV}" ]] || die "cannot read ${SHOWCASE_ENV} for GRAFANA_ADMIN_PASSWORD."

password="$(sed -n 's/^GRAFANA_ADMIN_PASSWORD=//p' "${SHOWCASE_ENV}" | tail -n 1)"

[[ -n "${password}" ]] ||
  die "${SHOWCASE_ENV} has no GRAFANA_ADMIN_PASSWORD; re-run install-ubuntu.sh to record one."

response="$(
  printf 'user = "admin:%s"\n' "${password}" |
    podman exec -i "${CONTAINER}" curl --silent --show-error --config - \
      --request POST --write-out '\n%{http_code}' \
      http://localhost:3000/api/admin/provisioning/alerting/reload
)" || die "the reload request to Grafana failed."

status="${response##*$'\n'}"
body="${response%$'\n'*}"

[[ "${status}" == "200" ]] || die "Grafana answered the reload with HTTP ${status}: ${body}"

# 3. Recorded only once Grafana has accepted the files, so a failed reload is retried next time.
printf '%s\n' "${current_stamp}" >"${STAMP_FILE}"

echo "reload-alert-rules: Grafana reloaded its alert rules (${body})"
