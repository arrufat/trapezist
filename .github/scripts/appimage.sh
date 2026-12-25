#!/usr/bin/env bash
# Build Trapezist-x86_64.AppImage. Ubuntu 26.04 is the oldest with libadwaita 1.8.
#
#   podman run --rm -v "$PWD:/src" -w /src ubuntu:26.04 .github/scripts/appimage.sh
set -euo pipefail

MUPDF_VERSION=1.28.7
MUPDF_SHA256=4052527c5064dc15033f8c2d842665afd409be520c9f52945ef703e5dec9d3ea
ZIG_VERSION=0.17.1
ZIG_SHA256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a

src=$PWD
work=$src/build/appimage
appdir=$work/AppDir
mkdir -p "$work"
rm -rf "$appdir"

export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q --no-install-recommends \
    ca-certificates curl xz-utils git file build-essential pkg-config gettext \
    libadwaita-1-dev libgtk-4-dev libglib2.0-dev-bin \
    libfreetype-dev libharfbuzz-dev zlib1g-dev libjpeg-dev libbrotli-dev libssl-dev \
    librsvg2-common adwaita-icon-theme desktop-file-utils appstream

# System font and image libraries, shared with GTK
if [[ ! -f /usr/local/lib/pkgconfig/mupdf.pc ]]; then
    cd "$work"
    curl -fsSL --retry 5 -o mupdf.tar.gz "https://mupdf.com/downloads/archive/mupdf-$MUPDF_VERSION-source.tar.gz"
    echo "$MUPDF_SHA256  mupdf.tar.gz" | sha256sum -c -
    rm -rf mupdf && mkdir mupdf && tar -xf mupdf.tar.gz -C mupdf --strip-components=1
    make -C mupdf -j"$(nproc)" shared=yes build=release prefix=/usr/local \
        HAVE_X11=no HAVE_GLUT=no \
        USE_SYSTEM_FREETYPE=yes USE_SYSTEM_HARFBUZZ=yes USE_SYSTEM_ZLIB=yes \
        USE_SYSTEM_LIBJPEG=yes USE_SYSTEM_BROTLI=yes \
        install-libs
    # MuPDF installs no pkg-config file
    install -d /usr/local/lib/pkgconfig
    cat > /usr/local/lib/pkgconfig/mupdf.pc <<EOF
prefix=/usr/local
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: mupdf
Description: MuPDF
Version: $MUPDF_VERSION
Libs: -L\${libdir} -lmupdf
Cflags: -I\${includedir}
EOF
    ldconfig
fi

cd "$work"
if [[ ! -x zig/zig ]]; then
    curl -fsSL --retry 5 -o zig.tar.xz "https://ziglang.org/download/$ZIG_VERSION/zig-x86_64-linux-$ZIG_VERSION.tar.xz"
    echo "$ZIG_SHA256  zig.tar.xz" | sha256sum -c -
    rm -rf zig && mkdir zig && tar -xf zig.tar.xz -C zig --strip-components=1
fi

# For the version string, in a checkout owned by another user
git config --global --add safe.directory "$src"
cd "$src"
"$work/zig/zig" build -Dcpu=baseline -Doptimize=fast --prefix "$appdir/usr"
install -Dm644 LICENSE "$appdir/usr/share/licenses/io.arrufat.trapezist/LICENSE"
# For desktops without the Adwaita icons
cp -a /usr/share/icons/Adwaita "$appdir/usr/share/icons/"

cd "$work"
for tool in linuxdeploy-x86_64.AppImage linuxdeploy-plugin-gtk.sh; do
    [[ -f $tool ]] && continue
    case $tool in
        linuxdeploy-*.AppImage) url=https://github.com/linuxdeploy/linuxdeploy/releases/download/continuous/$tool ;;
        *) url=https://raw.githubusercontent.com/linuxdeploy/linuxdeploy-plugin-gtk/master/$tool ;;
    esac
    curl -fsSL --retry 5 -o "$tool" "$url"
    chmod +x "$tool"
done

# No FUSE in containers
export APPIMAGE_EXTRACT_AND_RUN=1
export DEPLOY_GTK_VERSION=4
export PATH=$work:$PATH
# The plugin copies this folder, which GTK 4.22 no longer has
mkdir -p "$(pkg-config --variable=libdir gtk4)/gtk-4.0"
./linuxdeploy-x86_64.AppImage --appdir "$appdir" --plugin gtk \
    --desktop-file "$appdir/usr/share/applications/io.arrufat.trapezist.desktop" \
    --icon-file "$appdir/usr/share/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg"

# Drop the plugin's forced X11 backend and fixed theme: libadwaita follows the style
sed -i -e '/^COLOR_SCHEME=/,/^APPIMAGE_GTK_THEME=/d' -e '/GTK_THEME/d' -e '/GDK_BACKEND/d' \
    "$appdir"/apprun-hooks/*gtk*.sh

LDAI_OUTPUT=Trapezist-x86_64.AppImage ./linuxdeploy-x86_64.AppImage --appdir "$appdir" --output appimage
mv Trapezist-x86_64.AppImage "$src/"
ls -lh "$src/Trapezist-x86_64.AppImage"
