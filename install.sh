#!/usr/bin/env bash
# Install Shortmaker for the current user (Debian/KDE).
set -euo pipefail
cd "$(dirname "$0")"

BIN="$HOME/.local/bin/shortmaker"
APPS="$HOME/.local/share/applications"
ICONS="$HOME/.local/share/icons/hicolor/scalable/apps"

if ! python3 -c "import PySide6" >/dev/null 2>&1; then
  echo "PySide6 is missing. On Debian 13 install it with:"
  echo "    sudo apt install python3-pyside6.qtwidgets"
  exit 1
fi

mkdir -p "$BIN" "$APPS" "$ICONS"
install -m 755 shortmaker.py "$BIN/shortmaker.py"
install -m 755 split-video.sh "$BIN/split-video.sh"
install -m 644 shortmaker.svg "$ICONS/shortmaker.svg"

cat > "$APPS/shortmaker.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Shortmaker
GenericName=Video splitter
Comment=Split a video into 2:59 parts with title cards
Exec=python3 "$BIN/shortmaker.py" %F
Icon=shortmaker
Terminal=false
Categories=AudioVideo;Video;Utility;
Keywords=video;split;short;youtube;shorts;
MimeType=video/mp4;video/x-matroska;video/quicktime;video/webm;
StartupNotify=true
EOF

command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$APPS" >/dev/null 2>&1 || true

echo "Installed Shortmaker."
echo "  launcher : $APPS/shortmaker.desktop"
echo "  program  : $BIN/shortmaker.py"
echo "Start it from the KDE application menu (\"Shortmaker\") or with:"
echo "  python3 \"$BIN/shortmaker.py\""
