#!/bin/sh
# Gathers the strings to translate into po/trapezist.pot: from the Zig sources, through
# i18n.tr, trn and mark, read as C, and from the desktop and metainfo files
set -eu
cd "$(dirname "$0")/.."
pot=po/trapezist.pot
find src/gtk -name '*.zig' | sort | xargs grep -lE '\b(tr|trn|mark)\(' > po/POTFILES
xgettext --from-code=UTF-8 --language=C --keyword= --keyword=tr --keyword=trn:1,2 \
    --keyword=mark --add-comments=Translators: --force-po --package-name=trapezist \
    --msgid-bugs-address=https://github.com/arrufat/trapezist/issues \
    --files-from=po/POTFILES --output="$pot"
xgettext --from-code=UTF-8 --join-existing --keyword= --keyword=Name --keyword=GenericName \
    --keyword=Comment --keyword=Keywords --output="$pot" data/io.arrufat.trapezist.desktop
xgettext --from-code=UTF-8 --join-existing --output="$pot" data/io.arrufat.trapezist.metainfo.xml
