<p align="center">
  <img src="data/icons/hicolor/scalable/apps/io.arrufat.trapezist.svg" width="128" height="128" alt="">
</p>

<h1 align="center">Trapezist</h1>

<p align="center"><a href="https://trapezist.arrufat.io">trapezist.arrufat.io</a></p>

A fast PDF, EPUB, XPS and comic book viewer, built on [MuPDF](https://mupdf.com),
[GTK 4](https://gtk.org) and [libadwaita](https://gnome.pages.gitlab.gnome.org/libadwaita/),
and written in [Zig](https://ziglang.org).

It opens PDF, EPUB, MOBI, FB2, XPS, OpenXPS and CBZ files.

## Features

Viewers built on Poppler, such as Evince, Papers and Okular, can add annotations and form
data to a PDF, but Poppler can't rewrite one. [MuPDF](https://mupdf.com) can, and it does
the hard work behind everything below: Trapezist puts a window around what MuPDF already
does well. That's how a small viewer can edit PDFs in ways usually found only in paid apps
such as Adobe Acrobat Pro:

- **Redaction that removes content**: the text, image pixels and drawings under a mark are
  deleted from the file, not hidden under a black box.
- **Page organization**: reorder, rotate, delete and extract pages, insert pages from
  another document, merge PDFs into one or split one into several.
- **Cropping**: to the content, with a margin around it, page by page or one size for all;
  a margin off the page edges; or the removal of crops made earlier, by any app.
- **Compression**: rewrite a PDF smaller, removing unused and duplicate objects.
- **Password protection** with AES-256, with permissions for what readers may do, or its
  removal.
- **Flattening**: draw annotations and form fields into the page, so a signed form can no
  longer be changed.
- **Watermarks and Bates numbers**: text across the page or in a corner or margin, placed
  anywhere by dragging it in a preview, with numbers running on from one file to the next.
- **Pages per sheet**: 2 to 16 pages scaled onto each sheet, for handouts or saving paper.
- **Cut pages**: split scanned spreads in half, or any page into a grid, keeping links,
  bookmarks and annotations.
- **Posters**: print a page larger over several A4 or Letter sheets, with overlap, cut marks
  and labels for gluing them together.
- **Certificate signatures**: sign with a certificate file or a smart card (PKCS#11, such as
  the Spanish DNIe), with timestamps and long-term validation, and check signatures against
  the EU Trusted Lists.
- **On-page text editing**: retype paragraphs in the document's own fonts (including
  embedded Type 1 and CFF fonts), restyle, align, adjust spacing, and format lists;
  growing paragraphs push text below them down the page.
- **Presentation mode**: present PDF slides with an audience window, speaker notes console,
  PDF page transitions, laser pointer, live drawing, timer, and a slide overview grid.
- **Comparison**: two versions of a PDF side by side, with a list of the changes and a
  saved report.
- **Text recognition (OCR)** on scanned pages or a selected area, with languages downloaded
  as needed; the text can be edited or removed afterwards.
- **Form creation**: text fields, checkboxes, radio buttons and drop-downs, and form data
  exported or imported as FDF or XFDF.
- **Table extraction**: copy a table into a spreadsheet, or save it as CSV.
- **Area selection**: select a box anywhere on a page to copy or save it as an image, or
  copy the text in it, a column at a time.
- **Repair** of damaged files.
- **Bookmark editing**: add, rename, move, indent and delete.
- **Export** to Word (DOCX), OpenDocument (ODT), HTML, plain text, PNG images or a comic
  book; books can be saved as PDF.
- **Undo and redo** for every change.

And for everyday reading and review:

- Highlights, underlines, strike-outs, sticky notes, text typed on the page, lines,
  arrows, rectangles, ellipses, polygons, freehand drawing, pictures and stamps, with
  replies to comments.
- Forms filled in from the keyboard, and saved handwritten signatures placed on the page.
- Documents in tabs (opened in the background on middle-click), moved between windows by
  dragging them, with Back and Forward navigation buttons.
- Vim-style keyboard navigation with counts, marks, backward search, and link hints.
- A collection of every document in your library folders, browsed folder by folder, with
  details such as authors or a DOI written into the files and used to rename them.
- Optional GNOME Shell search provider for finding documents from the desktop overview.
- Interface translated into Catalan, German, Spanish, French, Italian, Japanese, Korean,
  Brazilian Portuguese, and Simplified Chinese.
- A dark mode that keeps colours recognizable.
- Ebooks with a choice of typeface and text size.
- Editable document metadata, PDF layers, dual pages and right-to-left reading.

## Install

### Windows

Install from the [Microsoft Store](https://apps.microsoft.com/detail/9P5HSJSN2XR9)
(recommended: automatic updates and no SmartScreen warning), or download the installer from the
[latest release](https://github.com/arrufat/trapezist/releases/latest/download/trapezist-setup-x86_64.exe),
or the portable zip from the [releases page](https://github.com/arrufat/trapezist/releases).

The direct installer doesn't need admin rights, and can offer Trapezist for its file types in
**Open with** and **Settings > Default apps**. Uninstalling removes everything it added.
The direct downloads aren't signed yet, so Windows SmartScreen warns about them: choose
**More info > Run anyway**.

### Linux

Download the Flatpak bundle from the
[latest release](https://github.com/arrufat/trapezist/releases/latest/download/trapezist-x86_64.flatpak)
and install it. It needs the GNOME runtime from Flathub, which most distributions already
have set up; the first command adds Flathub if yours doesn't.

```sh
flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak install --user trapezist-x86_64.flatpak
```

The bundle doesn't update itself: install a newer one the same way.

Or download the
[AppImage](https://github.com/arrufat/trapezist/releases/latest/download/Trapezist-x86_64.AppImage),
a single file that runs without installing. It needs a system as new as Ubuntu 26.04 or
Fedora 43; on older ones, use the Flatpak.

```sh
chmod +x Trapezist-x86_64.AppImage
./Trapezist-x86_64.AppImage
```

Or build it from source. You need Zig 0.17.1, GTK 4, libadwaita and MuPDF, with their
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
