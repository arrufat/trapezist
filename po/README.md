# Translations

To translate Trapezist into a language, as `ca`:

1. `zig build pot` gathers the strings into `trapezist.pot`.
2. `msginit -i po/trapezist.pot -o po/ca.po -l ca` starts `ca.po`, or `msgmerge -U po/ca.po
   po/trapezist.pot` brings an existing one up to date.
3. Add `ca` to `LINGUAS`, one language per line.

`zig build` then installs the app's translations, and the desktop and metainfo files with
theirs.
