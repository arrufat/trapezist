#!/bin/sh
# A desktop file and icon for debug builds, which run as io.arrufat.trapezist.Devel: the
# desktop shows that app's icon in the dock only once it finds them. Run from the source
# tree by `zig build devel`, with the icon to install.
set -eu
data="${XDG_DATA_HOME:-$HOME/.local/share}"
install -Dm644 "$1" "$data/icons/hicolor/scalable/apps/io.arrufat.trapezist.Devel.svg"
mkdir -p "$data/applications"
cat > "$data/applications/io.arrufat.trapezist.Devel.desktop" <<DESKTOP
[Desktop Entry]
Name=Trapezist (Development)
Exec=$PWD/zig-out/bin/tpz %U
Icon=io.arrufat.trapezist.Devel
Terminal=false
Type=Application
NoDisplay=true
StartupNotify=true
StartupWMClass=io.arrufat.trapezist.Devel
DESKTOP
echo "Installed io.arrufat.trapezist.Devel in $data"
