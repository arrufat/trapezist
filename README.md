<p align="center">
  <img src="data/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg" width="128" height="128" alt="">
</p>

<h1 align="center">Trapezist</h1>

A fast PDF, EPUB, XPS and comic book viewer, built on [MuPDF](https://mupdf.com),
[GTK 4](https://gtk.org) and [libadwaita](https://gnome.pages.gitlab.gnome.org/libadwaita/),
and written in [Zig](https://ziglang.org).

It opens PDF, EPUB, MOBI, FB2, XPS, OpenXPS and CBZ files.

## Install

### Windows

Download the installer from the
[latest release](https://github.com/arrufat/trapezist/releases/latest/download/trapezist-setup-x86_64.exe),
or the portable zip from the [releases page](https://github.com/arrufat/trapezist/releases).

The installer doesn't need admin rights, and can offer Trapezist for its file types in
**Open with** and **Settings > Default apps**. Uninstalling removes everything it added.
The releases aren't signed yet, so Windows SmartScreen warns about them: choose
**More info > Run anyway**.

### Linux

Build it from source. You need Zig 0.17.1, GTK 4, libadwaita and MuPDF, with their
development files.

```sh
zig build -Doptimize=fast --prefix ~/.local
```

This installs `tpz` in `~/.local/bin`, with its desktop entry and icons.

## Build

```sh
zig build run -- document.pdf   # build and run
zig build test                  # run the tests
```

## License

[GNU Affero General Public License v3.0](LICENSE)
