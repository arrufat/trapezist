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
mkdir -p "$data/gnome-shell/search-providers" "$data/dbus-1/services"
cat > "$data/gnome-shell/search-providers/io.arrufat.trapezist.Devel.search-provider.ini" <<PROVIDER
[Shell Search Provider]
DesktopId=io.arrufat.trapezist.Devel.desktop
BusName=io.arrufat.trapezist.Devel.SearchProvider
ObjectPath=/io/arrufat/trapezist/Devel/SearchProvider
Version=2
DefaultDisabled=true
PROVIDER
cat > "$data/dbus-1/services/io.arrufat.trapezist.Devel.SearchProvider.service" <<SERVICE
[D-BUS Service]
Name=io.arrufat.trapezist.Devel.SearchProvider
Exec=$PWD/zig-out/bin/tpz --search-provider
SERVICE
echo "Installed io.arrufat.trapezist.Devel in $data"
