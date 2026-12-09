#ifndef TPZ_C_H
#define TPZ_C_H

#include <adwaita.h>
#include <gtk/gtk.h>
#include <glib/gstdio.h>
/* For the keyfile settings backend */
#define G_SETTINGS_ENABLE_BACKEND
#include <gio/gsettingsbackend.h>
/* Installed fonts, to borrow glyphs that PDFs' subsets lack */
#include <fontconfig/fontconfig.h>
#ifndef _WIN32
/* The on-page editor's own font map, with PDFs' fonts in it */
#include <pango/pangocairo.h>
#include <pango/pangofc-fontmap.h>
#endif
#include <libintl.h>
#include <locale.h>

#endif /* TPZ_C_H */
