#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFIX="${HOME}/.local/bin"
INSTALL_LAUNCHD=1
HOUR=23
MINUTE=0
BACKUP_DIR=""
UNINSTALL=0

usage() {
	cat <<'EOF'
install.sh - Build, install callvault, and optionally set up nightly launchd sync

Usage:
  ./install.sh [options]

Options:
  --prefix <dir>       Install directory for callvault binary (default: ~/.local/bin)
  --no-launchd         Install binary only; skip nightly LaunchAgent setup
  --hour <0-23>        Hour for nightly sync in 24h local time (default: 23)
  --minute <0-59>      Minute for nightly sync (default: 0)
  --backup-dir <dir>   Custom backup destination (default: auto-detect Google Drive)
  --uninstall          Remove installed binary and LaunchAgent
  -h, --help           Show this help message

Examples:
  ./install.sh
  ./install.sh --no-launchd
  ./install.sh --prefix /usr/local/bin --hour 22 --minute 30
  ./install.sh --uninstall
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--prefix)
			PREFIX="${2:?--prefix requires a directory}"
			shift 2
			;;
		--no-launchd)
			INSTALL_LAUNCHD=0
			shift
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

BIN_DEST="${PREFIX}/callvault"

if [[ "${UNINSTALL}" -eq 1 ]]; then
	"${REPO_DIR}/scripts/install-launchd.sh" --uninstall
	rm -f "${BIN_DEST}"
	echo "Removed ${BIN_DEST}."
	exit 0
fi

echo "Building callvault (release)..."
(cd "${REPO_DIR}" && swift build -c release)

mkdir -p "${PREFIX}"
cp "${REPO_DIR}/.build/release/callvault" "${BIN_DEST}"
chmod 755 "${BIN_DEST}"
echo "Installed binary to ${BIN_DEST}"

if [[ "${INSTALL_LAUNCHD}" -eq 1 ]]; then
	LAUNCHD_ARGS=(--bin "${BIN_DEST}" --hour "${HOUR}" --minute "${MINUTE}")
	if [[ -n "${BACKUP_DIR}" ]]; then
		LAUNCHD_ARGS+=(--backup-dir "${BACKUP_DIR}")
	fi
	"${REPO_DIR}/scripts/install-launchd.sh" "${LAUNCHD_ARGS[@]}"
fi
