#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFIX="${HOME}/.local/bin"
INSTALL_LAUNCHD=0
HOUR=23
MINUTE=0
BACKUP_DIR=""
SIGN_IDENTITY="${CALLVAULT_SIGN_IDENTITY:-CallVault Local}"
SIGN_BINARY=1
CREATE_CERT=0
UNINSTALL=0

usage() {
	cat <<'EOF'
install.sh - Build, install callvault, and optionally set up nightly launchd sync

Usage:
  ./install.sh [options]

Options:
  --prefix <dir>       Install directory for callvault binary (default: ~/.local/bin)
  --launchd            Also install the nightly launchd sync LaunchAgent
  --hour <0-23>        Hour for nightly sync in 24h local time (default: 23, with --launchd)
  --minute <0-59>      Minute for nightly sync (default: 0, with --launchd)
  --backup-dir <dir>   Custom backup destination (default: uses ~/.config/callvault/config.env)
  --sign <identity>    Code-sign binary with Keychain identity (default: "CallVault Local")
  --create-cert        Create and trust a local self-signed Code Signing cert if missing
  --no-sign            Skip code signing (uses default ad-hoc signature)
  --uninstall          Remove installed binary and LaunchAgent
  -h, --help           Show this help message

Examples:
  ./install.sh
  ./install.sh --launchd
  ./install.sh --launchd --create-cert
  ./install.sh --prefix /usr/local/bin --launchd --hour 22 --minute 30
  ./install.sh --uninstall
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--prefix)
			PREFIX="${2:?--prefix requires a directory}"
			shift 2
			;;
		--launchd)
			INSTALL_LAUNCHD=1
			shift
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
		--sign)
			SIGN_IDENTITY="${2:?--sign requires a certificate name}"
			shift 2
			;;
		--create-cert)
			CREATE_CERT=1
			shift
			;;
		--no-sign)
			SIGN_BINARY=0
			shift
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

has_signing_identity() {
	security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"${SIGN_IDENTITY}\""
}

create_local_signing_cert() {
	echo "Creating self-signed Code Signing certificate '${SIGN_IDENTITY}' in login Keychain..."
	local tmp_dir
	tmp_dir="$(mktemp -d)"
	trap 'rm -rf "${tmp_dir}"' RETURN

	cat > "${tmp_dir}/cert.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
prompt             = no
x509_extensions    = codesign_ext

[ req_dn ]
CN = ${SIGN_IDENTITY}

[ codesign_ext ]
basicConstraints       = critical, CA:FALSE
keyUsage               = critical, digitalSignature
extendedKeyUsage       = critical, codeSigning
subjectKeyIdentifier   = hash
EOF
	/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
		-keyout "${tmp_dir}/key.pem" -out "${tmp_dir}/cert.pem" \
		-days 3650 -config "${tmp_dir}/cert.cnf" 2>/dev/null
	/usr/bin/openssl pkcs12 -export \
		-inkey "${tmp_dir}/key.pem" -in "${tmp_dir}/cert.pem" \
		-out "${tmp_dir}/cert.p12" -passout pass:callvault-tmp
	security import "${tmp_dir}/cert.p12" \
		-k "${HOME}/Library/Keychains/login.keychain-db" \
		-P "callvault-tmp" -T /usr/bin/codesign
	security add-trusted-cert -r trustRoot -p codeSign \
		-k "${HOME}/Library/Keychains/login.keychain-db" "${tmp_dir}/cert.pem"
}

echo "Building callvault (release)..."
(cd "${REPO_DIR}" && swift build -c release --product callvault)

mkdir -p "${PREFIX}"
cp "${REPO_DIR}/.build/release/callvault" "${BIN_DEST}"
chmod 755 "${BIN_DEST}"

if [[ "${SIGN_BINARY}" -eq 1 ]]; then
	if ! has_signing_identity && [[ "${CREATE_CERT}" -eq 1 ]]; then
		create_local_signing_cert
	fi
	if has_signing_identity; then
		codesign --force --sign "${SIGN_IDENTITY}" --identifier com.callvault.cli "${BIN_DEST}"
		echo "Signed ${BIN_DEST} with '${SIGN_IDENTITY}' (com.callvault.cli)"
	else
		echo "Tip: run './install.sh --create-cert' once to sign with a local certificate so macOS Full Disk Access persists across upgrades."
	fi
fi

echo "Installed binary to ${BIN_DEST}"

case ":${PATH}:" in
	*":${PREFIX}:"*) ;;
	*)
		echo ""
		echo "Note: ${PREFIX} is not in your PATH. Add it to your shell profile (~/.zshrc):"
		echo "  export PATH=\"${PREFIX}:\$PATH\""
		;;
esac

if [[ "${INSTALL_LAUNCHD}" -eq 1 ]]; then
	LAUNCHD_ARGS=(--bin "${BIN_DEST}" --hour "${HOUR}" --minute "${MINUTE}")
	if [[ -n "${BACKUP_DIR}" ]]; then
		LAUNCHD_ARGS+=(--backup-dir "${BACKUP_DIR}")
	fi
	"${REPO_DIR}/scripts/install-launchd.sh" "${LAUNCHD_ARGS[@]}"
fi
