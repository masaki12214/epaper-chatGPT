#!/bin/bash
# Pack plugin/chatgpt.koplugin into ~/services/sage-chatgpt/chatgpt-plugin.tar for the Sage's
# .adds/inkvt/chatgpt-install.sh (which fetches it over WiFi with KOReader's dbclient).
set -euo pipefail
K="$HOME/services/sage-chatgpt"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
cp -a "$K/plugin/chatgpt.koplugin" "$T/"
cd "$T/chatgpt.koplugin"
rm -f SHA256SUMS MD5SUMS VERSION
find . \( -name '*.bak' -o -name '*~' -o -name '*.orig' \) -delete
V=$(sed -n 's/.*version = "\([^"]*\)".*/\1/p' chatgpt/version.lua | head -1)
echo "$V $(date '+%Y-%m-%d %H:%M')" > VERSION
find . -type f ! -name SHA256SUMS ! -name MD5SUMS | sed 's|^\./||' | sort > "$T/files"
xargs -d '\n' sha256sum < "$T/files" > SHA256SUMS
xargs -d '\n' md5sum < "$T/files" > MD5SUMS
cd "$T"
tar -cf "$K/chatgpt-plugin.tar.new" chatgpt.koplugin
mv -f "$K/chatgpt-plugin.tar.new" "$K/chatgpt-plugin.tar"
echo "packed: $(cat chatgpt.koplugin/VERSION), $(wc -l < files) files, $(du -h "$K/chatgpt-plugin.tar" | cut -f1)"
