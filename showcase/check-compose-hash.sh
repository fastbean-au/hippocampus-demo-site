#!/usr/bin/env bash
#
# check-compose-hash.sh - say whether the next `podman compose up` on this host would be a targeted
# recreate or a FULL-STACK bounce, before anything runs. Read-only: it starts, stops and pulls nothing.
#
# podman-compose 1.0.6 stamps every container with a hash of the WHOLE compose file (after variable
# substitution), and on any `up` it compares that label against the file's current hash. If ANY
# container differs, it runs a full-project `down` first, ignoring --no-deps and the named service
# (podman_compose.py, `diff_hashes`). So after a compose edit, the next targeted deploy is not
# targeted: Postgres, OpenSearch, Keycloak and every console go down with it, and the book store is
# reset. The deploy scripts recover from that afterwards; this check is how to refuse it beforehand.
#
# The hash is computed with the installed podman_compose module's own normalize / rec_subs /
# rec_merge, so it cannot drift from the podman-compose actually on the host, and with the unit's
# environment file loaded, as the deploy scripts load it, because the YAML substitutes from it.
#
# Usage (run as root, from a checkout of this repository):
#
#   sudo ./showcase/check-compose-hash.sh                     # the compose file as it is on disk
#   sudo ./showcase/check-compose-hash.sh --rev origin/main   # as it would be after a pull
#
# Exit status: 0 when every container carries the hash the file would produce (a targeted deploy
# stays targeted); 1 when any differs (the next `up` is a full bounce); 2 when it could not tell.
#
# Options:
#   --rev <git revision>     Hash the compose file as it is at this revision instead of on disk, so
#                            a deploy can refuse BEFORE `git pull` brings a compose edit in.
#   -h, --help               Show this help and exit.
#
set -euo pipefail

COMPOSE_FILE="showcase/compose.showcase-combined.yaml"
PROJECT="showcase"
SHOWCASE_ENV="${SHOWCASE_ENV:-/etc/hippocampus-showcase/showcase.env}"
REV=""

usage() {
  # Print the leading comment block (the lines between the shebang and `set -euo pipefail`) as help,
  # stopping at the first line that is not a comment, so the help cannot drift from the block.
  awk 'NR > 2 { if (!/^#/) exit; print }' "$0" | sed 's/^# \{0,1\}//'
}

cant_tell() {
  echo "check-compose-hash: cannot tell - $*" >&2

  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in

    --rev)
      REV="${2:-}"
      [[ -n "${REV}" ]] || cant_tell "--rev needs a git revision"
      shift 2
      ;;

    -h | --help)
      usage

      exit 0
      ;;

    *)
      cant_tell "unknown option: $1 (try --help)"
      ;;

  esac
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_DIR}"

[[ -r "${SHOWCASE_ENV}" ]] || cant_tell "cannot read ${SHOWCASE_ENV} (run as root, or set SHOWCASE_ENV)"

# The file to hash: the working copy, or the revision's copy in a temporary file. Where the file sits
# does not change the hash (podman-compose adds its directory only after hashing), so a temporary
# path is faithful.
COMPOSE_PATH="${REPO_DIR}/${COMPOSE_FILE}"
if [[ -n "${REV}" ]]; then
  COMPOSE_PATH="$(mktemp)"
  trap 'rm -f "${COMPOSE_PATH}"' EXIT
  git show "${REV}:${COMPOSE_FILE}" >"${COMPOSE_PATH}" 2>/dev/null ||
    cant_tell "${COMPOSE_FILE} is not in revision ${REV}"
fi

# The labels the running project carries, one per container (stopped ones count: compose's own
# comparison passes -a).
mapfile -t LABELS < <(podman ps -a \
  --filter "label=io.podman.compose.project=${PROJECT}" \
  --format '{{.Names}} {{index .Labels "io.podman.compose.config-hash"}}')

[[ ${#LABELS[@]} -gt 0 ]] || cant_tell "no containers in project ${PROJECT}"

# Load the environment the unit runs compose with, so the substitution matches.
set -a
# shellcheck disable=SC1090
. "${SHOWCASE_ENV}"
set +a

WANT="$(
  python3 - "${COMPOSE_PATH}" "${REPO_DIR}/showcase" <<'PY'
import hashlib
import json
import os
import sys

import yaml

import podman_compose as pc

path, project_dir = sys.argv[1], sys.argv[2]

# The environment podman-compose substitutes from: the process environment, the project's .env
# (absent on the showcase, but compose would read it) and the COMPOSE_* entries it adds itself.
environ = dict(os.environ)
environ.update(pc.dotenv_to_dict(os.path.join(project_dir, ".env")))
environ.update(
    {
        "COMPOSE_PROJECT_DIR": project_dir,
        "COMPOSE_FILE": "showcase/compose.showcase-combined.yaml",
        "COMPOSE_PATH_SEPARATOR": os.pathsep,
    }
)

with open(path, "r", encoding="utf-8") as f:
    content = yaml.safe_load(f)

compose = {}
pc.rec_merge(compose, pc.rec_subs(pc.normalize(content), environ))
print(hashlib.sha256(json.dumps(compose, separators=(",", ":")).encode("utf-8")).hexdigest())
PY
)" || cant_tell "could not compute the hash with the installed podman_compose module"

STALE=()
for line in "${LABELS[@]}"; do
  name="${line%% *}"
  have="${line#* }"

  if [[ -n "${have}" && "${have}" != "${WANT}" ]]; then
    STALE+=("${name}")
  fi
done

WHAT="${COMPOSE_FILE}${REV:+ at ${REV}}"

if [[ ${#STALE[@]} -eq 0 ]]; then
  echo "check-compose-hash: OK - all ${#LABELS[@]} containers match ${WHAT} (${WANT:0:12});" \
    "a targeted deploy stays targeted"

  exit 0
fi

echo "check-compose-hash: FULL BOUNCE - ${#STALE[@]} of ${#LABELS[@]} containers do not match" \
  "${WHAT} (${WANT:0:12}), so the next \`up\` downs the whole project:" >&2
printf '  %s\n' "${STALE[@]}" >&2

exit 1
