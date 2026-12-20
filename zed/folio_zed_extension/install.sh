#!/usr/bin/env bash
# Installs the packaged extension archive into Zed. Run with: bazel run //:install_zed_extension
set -euo pipefail

ARCHIVE="${1:?usage: install.sh <archive.tar.gz>}"
if [[ -z "${ZED_EXTENSIONS_DIR:-}" ]]; then
  case "$(uname -s)" in
    Darwin)
      ZED_EXTENSIONS_DIR="${HOME}/Library/Application Support/Zed/extensions"
      ;;
    *)
      ZED_EXTENSIONS_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/zed/extensions"
      ;;
  esac
fi
INSTALL_DIR="${ZED_EXTENSIONS_DIR}/installed/folio-markdown-outline"

rm -rf "${INSTALL_DIR}"
mkdir -p "${INSTALL_DIR}"
tar -xmzf "${ARCHIVE}" -C "${INSTALL_DIR}"

# Zed rebuilds its extension index on launch or reload when index.json is missing.
rm -f "${ZED_EXTENSIONS_DIR}/index.json"

VERSION="$(awk -F'"' '/^version[[:space:]]*=/ { print $2; exit }' "${INSTALL_DIR}/extension.toml")"
echo "Installed Folio Markdown & LaTeX extension v${VERSION} to:"
echo "   ${INSTALL_DIR}"
echo "Open a .md file in Zed and run 'markdown: open preview' (Cmd-K V / Cmd-Shift-V)."
