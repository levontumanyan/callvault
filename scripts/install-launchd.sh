#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMPLATE="${REPO_DIR}/launchd/com.callvault.sync.plist.template"
LABEL="com.callvault.sync"
PLIST_DEST="${HOME}/Library/LaunchAgents/${LABEL}.plist"
DATA_DIR="${CALLVAULT_DATA_DIR:-${HOME}/.local/share/callvault}"
LOG_PATH="${DATA_DIR}/sync.log"

CALLVAULT_BIN=""
HOUR=23
MINUTE=0
BACKUP_DIR=""
UNINSTALL=0

usage() {
	cat <<'EOF'
install-launchd.sh - Install or remove the nightly callvault sync LaunchAgent

Usage:
  ./scripts/install-launchd.sh [options]

Options:
  --bin <path>         Path to compiled callvault binary (default: auto-detected)
  --hour <0-23>        Hour to run daily sync in 24h local time (default: 23)
  --minute <0-59>      Minute to run daily sync (default: 0)
  --backup-dir <dir>   Custom backup destination (default: uses ~/.config/callvault/config.env)
  --uninstall          Unload and remove ~/Library/LaunchAgents/com.callvault.sync.plist
  -h, --help           Show this help message

Examples:
  ./scripts/install-launchd.sh
  ./scripts/install-launchd.sh --hour 22 --minute 30
  ./scripts/install-launchd.sh --bin /usr/local/bin/callvault --backup-dir ~/Backups/callvault
  ./scripts/install-launchd.sh --uninstall
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--bin)
			CALLVAULT_BIN="${2:?--bin requires a path}"
			shift 2
			;;
		--hour)
			HOUR="${2:?--hour requires an integer}"
			shift 2
			;;
		--minute)
			MINUTE="${2:?--minute requires an integer}"
			shift 2
			;;
		--backup-dir)
			BACKUP_DIR="${2:?--backup-dir requires a path}"
			shift 2
			;;
		--uninstall)
			UNINSTALL=1
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "Unknown option: $1" >&2
			usage >&2
			exit 1
			;;
	esac
done

UID_NUM="$(id -u)"

if [[ "${UNINSTALL}" -eq 1 ]]; then
	launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
	rm -f "${PLIST_DEST}"
	echo "Uninstalled ${LABEL} (${PLIST_DEST})."
	exit 0
fi

if [[ -z "${CALLVAULT_BIN}" ]]; then
	if command -v callvault >/dev/null 2>&1; then
		CALLVAULT_BIN="$(command -v callvault)"
	elif [[ -x "${REPO_DIR}/.build/release/callvault" ]]; then
		CALLVAULT_BIN="${REPO_DIR}/.build/release/callvault"
	else
		echo "Error: callvault binary not found. Run 'swift build -c release' or pass --bin <path>." >&2
		exit 1
	fi
fi

if [[ ! -x "${CALLVAULT_BIN}" ]]; then
	echo "Error: '${CALLVAULT_BIN}' is not executable." >&2
	exit 1
fi

mkdir -p "$(dirname "${PLIST_DEST}")" "${DATA_DIR}"

BACKUP_ARGS=""
if [[ -n "${BACKUP_DIR}" ]]; then
	BACKUP_ARGS=$'\n\t\t<string>--backup-dir</string>\n\t\t<string>'"${BACKUP_DIR}"'</string>'
fi

export CALLVAULT_BIN HOUR MINUTE LOG_PATH BACKUP_ARGS HOME
python3 - "${TEMPLATE}" "${PLIST_DEST}" <<'PY'
import os, sys

template_path, dest_path = sys.argv[1], sys.argv[2]
with open(template_path, "r", encoding="utf-8") as f:
	content = f.read()

replacements = {
	"__CALLVAULT_BIN__": os.environ["CALLVAULT_BIN"],
	"__BACKUP_ARGS__": os.environ["BACKUP_ARGS"],
	"__HOUR__": os.environ["HOUR"],
	"__MINUTE__": os.environ["MINUTE"],
	"__LOG_PATH__": os.environ["LOG_PATH"],
	"__HOME__": os.environ["HOME"],
}
for k, v in replacements.items():
	content = content.replace(k, v)

with open(dest_path, "w", encoding="utf-8") as f:
	f.write(content)
PY

launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
launchctl bootstrap "gui/${UID_NUM}" "${PLIST_DEST}"

printf "Installed and loaded %s\n" "${PLIST_DEST}"
printf "  Binary:   %s\n" "${CALLVAULT_BIN}"
printf "  Schedule: Daily at %02d:%02d\n" "${HOUR}" "${MINUTE}"
printf "  Log:      %s\n" "${LOG_PATH}"
printf "\nNote: Grant Full Disk Access and Speech Recognition to '%s' in System Settings > Privacy & Security.\n" "${CALLVAULT_BIN}"
