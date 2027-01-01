/* One-call fz_try wrappers, so a MuPDF longjmp never crosses a Zig frame. Logic stays
 * in Zig; call anything that may throw through mupdf.call. */

#ifndef TPZ_MUPDF_SHIM_H
#define TPZ_MUPDF_SHIM_H

/* translate-c can't parse bionic's fortified overloads; the C compile keeps them */
#if defined(TPZ_TRANSLATE_C) && defined(__ANDROID__)
#undef _FORTIFY_SOURCE
#endif

/* wasi-libc leaves wchar_t to the compiler's stddef.h, but translate-c finds musl's
 * generic one first, which leaves it to wasi-libc */
#if defined(TPZ_TRANSLATE_C) && defined(__wasi__)
typedef __WCHAR_TYPE__ wchar_t;
#define __DEFINED_wchar_t
#endif

#include <stddef.h>
#include <stdint.h>

#include <mupdf/fitz.h>
#include <mupdf/pdf.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- MuPDF calls that may throw ----
 * tpz_<call>(fz, args..., [&result]): 0 on success, -1 if it threw (see
 * fz_caught_message). From Zig: mupdf.call(fz, .<call>, .{args...}).
 *
 * Add DO for void calls, GET (result type first) for the rest. Pure accessors need no
 * wrapper; reading a PDF object may resolve an indirect one and throw. */

#define TPZ_ARGS(...) __VA_ARGS__

/* Builds against MuPDF's Android AAR define TPZ_NO_RECOLOR: it leaves these out */
#ifdef TPZ_NO_RECOLOR
#define TPZ_RECOLOR_CALLS(DO, GET)
#else
#define TPZ_RECOLOR_CALLS(DO, GET) \
    DO(pdf_recolor_page, (fz_context *fz, pdf_document *doc, int number, const pdf_recolor_options *opts), (fz, doc, number, opts)) \
    DO(pdf_remove_output_intents, (fz_context *fz, pdf_document *doc), (fz, doc))
#endif

/* Builds against MuPDF's Android AAR define TPZ_NO_OCR: it has no OCR device */
#ifdef TPZ_NO_OCR
#define TPZ_OCR_CALLS(DO, GET)
#else
#define TPZ_OCR_CALLS(DO, GET) \
    GET(fz_device *, fz_new_ocr_device, (fz_context *fz, fz_device *target, fz_matrix ctm, fz_rect mediabox, int with_list, const char *language, const char *datadir, int (*progress)(fz_context *, void *, int), void *progress_arg), (fz, target, ctm, mediabox, with_list, language, datadir, progress, progress_arg))
#endif

#define TPZ_CALLS(DO, GET) \
    DO(pdf_set_annot_rect, (fz_context *fz, pdf_annot *annot, fz_rect rect), (fz, annot, rect)) \
    DO(pdf_set_annot_author, (fz_context *fz, pdf_annot *annot, const char *author), (fz, annot, author)) \
    DO(pdf_set_annot_creation_date, (fz_context *fz, pdf_annot *annot, int64_t time), (fz, annot, time)) \
    DO(pdf_set_annot_modification_date, (fz_context *fz, pdf_annot *annot, int64_t time), (fz, annot, time)) \
    DO(pdf_set_annot_stamp_image, (fz_context *fz, pdf_annot *annot, fz_image *image), (fz, annot, image)) \
    DO(pdf_set_annot_contents, (fz_context *fz, pdf_annot *annot, const char *text), (fz, annot, text)) \
    DO(pdf_set_annot_quad_points, (fz_context *fz, pdf_annot *annot, int n, const fz_quad *quads), (fz, annot, n, quads)) \
    DO(pdf_set_annot_line, (fz_context *fz, pdf_annot *annot, fz_point a, fz_point b), (fz, annot, a, b)) \
    DO(pdf_set_annot_line_ending_styles, (fz_context *fz, pdf_annot *annot, enum pdf_line_ending start, enum pdf_line_ending end), (fz, annot, start, end)) \
    DO(pdf_set_annot_ink_list, (fz_context *fz, pdf_annot *annot, int n, const int *counts, const fz_point *points), (fz, annot, n, counts, points)) \
    DO(pdf_set_annot_vertices, (fz_context *fz, pdf_annot *annot, int n, const fz_point *points), (fz, annot, n, points)) \
    DO(pdf_set_annot_intent, (fz_context *fz, pdf_annot *annot, enum pdf_intent intent), (fz, annot, intent)) \
    DO(pdf_set_annot_border_width, (fz_context *fz, pdf_annot *annot, float width), (fz, annot, width)) \
    DO(pdf_set_annot_color, (fz_context *fz, pdf_annot *annot, int n, const float *color), (fz, annot, n, color)) \
    DO(pdf_set_annot_default_appearance, (fz_context *fz, pdf_annot *annot, const char *font, float size, int n, const float *color), (fz, annot, font, size, n, color)) \
    DO(pdf_set_annot_opacity, (fz_context *fz, pdf_annot *annot, float opacity), (fz, annot, opacity)) \
    DO(pdf_set_annot_icon_name, (fz_context *fz, pdf_annot *annot, const char *name), (fz, annot, name)) \
    DO(pdf_set_annot_appearance_from_display_list, (fz_context *fz, pdf_annot *annot, const char *appearance, const char *state, fz_matrix ctm, fz_display_list *list), (fz, annot, appearance, state, ctm, list)) \
    DO(pdf_set_annot_appearance, (fz_context *fz, pdf_annot *annot, const char *appearance, const char *state, fz_matrix ctm, fz_rect bbox, pdf_obj *res, fz_buffer *contents), (fz, annot, appearance, state, ctm, bbox, res, contents)) \
    DO(pdf_set_annot_field_value, (fz_context *fz, pdf_document *doc, pdf_annot *annot, const char *text, int ignore_triggers), (fz, doc, annot, text, ignore_triggers)) \
    DO(pdf_annot_line, (fz_context *fz, pdf_annot *annot, fz_point *a, fz_point *b), (fz, annot, a, b)) \
    DO(pdf_update_annot, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    DO(pdf_toggle_widget, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    DO(pdf_apply_redaction, (fz_context *fz, pdf_annot *annot, pdf_redact_options *opts), (fz, annot, opts)) \
    DO(pdf_delete_annot, (fz_context *fz, pdf_page *page, pdf_annot *annot), (fz, page, annot)) \
    DO(pdf_update_page, (fz_context *fz, pdf_page *page), (fz, page)) \
    DO(pdf_page_transform, (fz_context *fz, pdf_page *page, fz_rect *box, fz_matrix *ctm), (fz, page, box, ctm)) \
    DO(pdf_page_obj_transform, (fz_context *fz, pdf_obj *page, fz_rect *box, fz_matrix *ctm), (fz, page, box, ctm)) \
    DO(pdf_dict_put, (fz_context *fz, pdf_obj *obj, pdf_obj *key, pdf_obj *val), (fz, obj, key, val)) \
    DO(pdf_dict_put_drop, (fz_context *fz, pdf_obj *obj, pdf_obj *key, pdf_obj *val), (fz, obj, key, val)) \
    DO(pdf_dict_del, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    DO(pdf_dict_dels, (fz_context *fz, pdf_obj *obj, const char *key), (fz, obj, key)) \
    DO(pdf_dict_put_int, (fz_context *fz, pdf_obj *obj, pdf_obj *key, int64_t x), (fz, obj, key, x)) \
    DO(pdf_dict_put_real, (fz_context *fz, pdf_obj *obj, pdf_obj *key, double x), (fz, obj, key, x)) \
    DO(pdf_dict_put_rect, (fz_context *fz, pdf_obj *obj, pdf_obj *key, fz_rect x), (fz, obj, key, x)) \
    DO(pdf_dict_put_text_string, (fz_context *fz, pdf_obj *obj, pdf_obj *key, const char *x), (fz, obj, key, x)) \
    DO(pdf_array_push, (fz_context *fz, pdf_obj *array, pdf_obj *obj), (fz, array, obj)) \
    DO(pdf_array_put, (fz_context *fz, pdf_obj *array, int i, pdf_obj *obj), (fz, array, i, obj)) \
    DO(pdf_dict_put_name, (fz_context *fz, pdf_obj *obj, pdf_obj *key, const char *x), (fz, obj, key, x)) \
    DO(pdf_dict_put_date, (fz_context *fz, pdf_obj *obj, pdf_obj *key, int64_t t), (fz, obj, key, t)) \
    DO(pdf_update_stream, (fz_context *fz, pdf_document *doc, pdf_obj *ref, fz_buffer *buf, int compressed), (fz, doc, ref, buf, compressed)) \
    DO(fz_fill_text, (fz_context *fz, fz_device *dev, const fz_text *text, fz_matrix ctm, fz_colorspace *cs, const float *color, float alpha, fz_color_params params), (fz, dev, text, ctm, cs, color, alpha, params)) \
    DO(pdf_dict_puts, (fz_context *fz, pdf_obj *obj, const char *key, pdf_obj *val), (fz, obj, key, val)) \
    GET(fz_device *, pdf_page_write, (fz_context *fz, pdf_document *doc, fz_rect mediabox, pdf_obj **res, fz_buffer **contents), (fz, doc, mediabox, res, contents)) \
    GET(fz_text *, fz_new_text, (fz_context *fz), (fz)) \
    GET(fz_matrix, fz_show_string, (fz_context *fz, fz_text *text, fz_font *font, fz_matrix trm, const char *s, int wmode, int bidi, fz_bidi_direction dir, fz_text_language lang), (fz, text, font, trm, s, wmode, bidi, dir, lang)) \
    DO(fz_show_glyph, (fz_context *fz, fz_text *text, fz_font *font, fz_matrix trm, int glyph, int unicode, int wmode, int bidi, fz_bidi_direction dir, fz_text_language lang), (fz, text, font, trm, glyph, unicode, wmode, bidi, dir, lang)) \
    GET(int, fz_encode_character_with_fallback, (fz_context *fz, fz_font *font, int unicode, int script, int language, fz_font **found), (fz, font, unicode, script, language, found)) \
    GET(fz_rect, fz_bound_glyph, (fz_context *fz, fz_font *font, int glyph, fz_matrix trm), (fz, font, glyph, trm)) \
    GET(fz_path *, fz_outline_glyph, (fz_context *fz, fz_font *font, int glyph, fz_matrix trm), (fz, font, glyph, trm)) \
    DO(fz_walk_path, (fz_context *fz, const fz_path *path, const fz_path_walker *walker, void *arg), (fz, path, walker, arg)) \
    GET(pdf_obj *, pdf_add_cid_font, (fz_context *fz, pdf_document *doc, fz_font *font), (fz, doc, font)) \
    GET(pdf_obj *, pdf_add_simple_font, (fz_context *fz, pdf_document *doc, fz_font *font, int encoding), (fz, doc, font, encoding)) \
    GET(fz_buffer *, fz_read_file, (fz_context *fz, const char *path), (fz, path)) \
    GET(fz_font *, fz_new_font_from_memory, (fz_context *fz, const char *name, const unsigned char *data, int len, int index, int use_glyph_bbox), (fz, name, data, len, index, use_glyph_bbox)) \
    GET(fz_font *, fz_new_font_from_buffer, (fz_context *fz, const char *name, fz_buffer *buffer, int index, int use_glyph_bbox), (fz, name, buffer, index, use_glyph_bbox)) \
    GET(fz_buffer *, fz_extract_ttf_from_ttc, (fz_context *fz, fz_font *font), (fz, font)) \
    GET(fz_buffer *, fz_subset_ttf_for_gids, (fz_context *fz, fz_buffer *orig, int *gids, int num_gids, int symbolic, int cidfont), (fz, orig, gids, num_gids, symbolic, cidfont)) \
    DO(fz_font_digest, (fz_context *fz, fz_font *font, unsigned char *digest), (fz, font, digest)) \
    GET(pdf_font_desc *, pdf_load_font, (fz_context *fz, pdf_document *doc, pdf_resource_stack *rdb, pdf_obj *obj), (fz, doc, rdb, obj)) \
    GET(int, pdf_font_cid_to_gid, (fz_context *fz, pdf_font_desc *desc, int cid), (fz, desc, cid)) \
    GET(pdf_hmtx, pdf_lookup_hmtx, (fz_context *fz, pdf_font_desc *desc, int cid), (fz, desc, cid)) \
    GET(pdf_obj *, pdf_new_xobject, (fz_context *fz, pdf_document *doc, fz_rect bbox, fz_matrix matrix, pdf_obj *res, fz_buffer *contents), (fz, doc, bbox, matrix, res, contents)) \
    GET(fz_buffer *, pdf_load_stream, (fz_context *fz, pdf_obj *ref), (fz, ref)) \
    GET(fz_archive *, fz_open_archive, (fz_context *fz, const char *path), (fz, path)) \
    GET(fz_buffer *, fz_try_read_archive_entry, (fz_context *fz, fz_archive *arch, const char *name), (fz, arch, name)) \
    GET(fz_xml *, fz_try_parse_xml_archive_entry, (fz_context *fz, fz_archive *dir, const char *filename, int preserve_white), (fz, dir, filename, preserve_white)) \
    GET(fz_xml *, fz_parse_xml, (fz_context *fz, fz_buffer *buf, int preserve_white), (fz, buf, preserve_white)) \
    GET(char *, fz_format_link_uri, (fz_context *fz, fz_document *doc, fz_link_dest dest), (fz, doc, dest)) \
    GET(pdf_obj *, pdf_new_dest_from_link, (fz_context *fz, pdf_document *doc, const char *uri, int is_remote), (fz, doc, uri, is_remote)) \
    GET(fz_stream *, pdf_open_contents_stream, (fz_context *fz, pdf_document *doc, pdf_obj *obj), (fz, doc, obj)) \
    GET(fz_buffer *, fz_read_all, (fz_context *fz, fz_stream *stm, size_t initial), (fz, stm, initial)) \
    DO(fz_append_data, (fz_context *fz, fz_buffer *buf, const void *data, size_t len), (fz, buf, data, len)) \
    GET(pdf_obj *, pdf_add_stream, (fz_context *fz, pdf_document *doc, fz_buffer *buf, pdf_obj *obj, int compressed), (fz, doc, buf, obj, compressed)) \
    GET(pdf_obj *, pdf_add_object, (fz_context *fz, pdf_document *doc, pdf_obj *obj), (fz, doc, obj)) \
    DO(pdf_flatten_inheritable_page_items, (fz_context *fz, pdf_obj *page), (fz, page)) \
    GET(pdf_obj *, pdf_copy_dict, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_is_array, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_to_bool, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(fz_stext_block *, fz_find_table_within_bounds, (fz_context *fz, fz_stext_page *page, fz_rect bounds, const fz_table_hunt_options *opts), (fz, page, bounds, opts)) \
    DO(pdf_array_push_text_string, (fz_context *fz, pdf_obj *array, const char *x), (fz, array, x)) \
    DO(pdf_set_annot_filespec, (fz_context *fz, pdf_annot *annot, pdf_obj *fs), (fz, annot, fs)) \
    DO(pdf_array_push_real, (fz_context *fz, pdf_obj *array, double x), (fz, array, x)) \
    DO(pdf_rearrange_pages, (fz_context *fz, pdf_document *doc, int count, const int *pages, pdf_clean_options_structure structure), (fz, doc, count, pages, structure)) \
    DO(pdf_insert_page, (fz_context *fz, pdf_document *doc, int at, pdf_obj *page), (fz, doc, at, page)) \
    DO(pdf_graft_mapped_page, (fz_context *fz, pdf_graft_map *map, int to, pdf_document *src, int from), (fz, map, to, src, from)) \
    DO(pdf_write_document, (fz_context *fz, pdf_document *doc, fz_output *out, const pdf_write_options *opts), (fz, doc, out, opts)) \
    DO(fz_close_output, (fz_context *fz, fz_output *out), (fz, out)) \
    DO(fz_write_buffer, (fz_context *fz, fz_output *out, fz_buffer *buf), (fz, out, buf)) \
    DO(fz_clear_pixmap_with_value, (fz_context *fz, fz_pixmap *pix, int value), (fz, pix, value)) \
    DO(fz_run_display_list, (fz_context *fz, fz_display_list *list, fz_device *dev, fz_matrix ctm, fz_rect scissor, fz_cookie *cookie), (fz, list, dev, ctm, scissor, cookie)) \
    DO(fz_close_device, (fz_context *fz, fz_device *dev), (fz, dev)) \
    DO(pdf_annot_color, (fz_context *fz, pdf_annot *annot, int *n, float *color), (fz, annot, n, color)) \
    GET(float, pdf_to_real, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    DO(pdf_annot_default_appearance, (fz_context *fz, pdf_annot *annot, const char **font, float *size, int *n, float *color), (fz, annot, font, size, n, color)) \
    DO(fz_convert_color, (fz_context *fz, fz_colorspace *ss, const float *sv, fz_colorspace *ds, float *dv, fz_colorspace *is, fz_color_params params), (fz, ss, sv, ds, dv, is, params)) \
    DO(pdf_run_annot, (fz_context *fz, pdf_annot *annot, fz_device *dev, fz_matrix ctm, fz_cookie *cookie), (fz, annot, dev, ctm, cookie)) \
    DO(pdf_run_page_contents, (fz_context *fz, pdf_page *page, fz_device *dev, fz_matrix ctm, fz_cookie *cookie), (fz, page, dev, ctm, cookie)) \
    DO(fz_run_page, (fz_context *fz, fz_page *page, fz_device *dev, fz_matrix ctm, fz_cookie *cookie), (fz, page, dev, ctm, cookie)) \
    DO(pdf_save_document, (fz_context *fz, pdf_document *doc, const char *filename, const pdf_write_options *opts), (fz, doc, filename, opts)) \
    DO(fz_seek, (fz_context *fz, fz_stream *stm, int64_t offset, int whence), (fz, stm, offset, whence)) \
    GET(size_t, fz_read, (fz_context *fz, fz_stream *stm, unsigned char *data, size_t len), (fz, stm, data, len)) \
    DO(pdf_bake_document, (fz_context *fz, pdf_document *doc, int bake_annots, int bake_widgets), (fz, doc, bake_annots, bake_widgets)) \
    TPZ_RECOLOR_CALLS(DO, GET) \
    TPZ_OCR_CALLS(DO, GET) \
    GET(fz_device *, fz_new_device_of_size, (fz_context *fz, int size), (fz, size)) \
    DO(pdf_rewrite_images, (fz_context *fz, pdf_document *doc, pdf_image_rewriter_options *opts), (fz, doc, opts)) \
    DO(pdf_subset_fonts, (fz_context *fz, pdf_document *doc, int pages_len, const int *pages), (fz, doc, pages_len, pages)) \
    DO(pdf_enable_journal, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    DO(pdf_begin_operation, (fz_context *fz, pdf_document *doc, const char *operation), (fz, doc, operation)) \
    DO(pdf_begin_implicit_operation, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    DO(pdf_end_operation, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    DO(pdf_abandon_operation, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    DO(pdf_undo, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    DO(pdf_redo, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    DO(fz_format_output_path, (fz_context *fz, char *path, size_t size, const char *fmt, int page), (fz, path, size, fmt, page)) \
    DO(fz_save_pixmap_as_png, (fz_context *fz, fz_pixmap *pix, const char *filename), (fz, pix, filename)) \
    DO(fz_end_page, (fz_context *fz, fz_document_writer *wri), (fz, wri)) \
    DO(fz_close_document_writer, (fz_context *fz, fz_document_writer *wri), (fz, wri)) \
    GET(int, pdf_authenticate_password, (fz_context *fz, pdf_document *doc, const char *pw), (fz, doc, pw)) \
    GET(int, pdf_can_be_saved_incrementally, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(int64_t, fz_tell, (fz_context *fz, fz_stream *stm), (fz, stm)) \
    GET(int, fz_count_pages, (fz_context *fz, fz_document *doc), (fz, doc)) \
    GET(fz_pixmap *, fz_new_pixmap_from_page, (fz_context *fz, fz_page *page, fz_matrix ctm, fz_colorspace *cs, int alpha), (fz, page, ctm, cs, alpha)) \
    GET(fz_pixmap *, fz_new_pixmap_from_page_contents, (fz_context *fz, fz_page *page, fz_matrix ctm, fz_colorspace *cs, int alpha), (fz, page, ctm, cs, alpha)) \
    GET(fz_buffer *, fz_new_buffer_from_pixmap_as_png, (fz_context *fz, fz_pixmap *pixmap, fz_color_params color_params), (fz, pixmap, color_params)) \
    GET(fz_document_writer *, fz_new_document_writer, (fz_context *fz, const char *path, const char *format, const char *options), (fz, path, format, options)) \
    GET(fz_document_writer *, fz_new_document_writer_with_output, (fz_context *fz, fz_output *output, const char *format, const char *options), (fz, output, format, options)) \
    GET(fz_document_writer *, fz_new_svg_writer_with_output, (fz_context *fz, fz_output *output, const char *options), (fz, output, options)) \
    GET(fz_zip_writer *, fz_new_zip_writer_with_output, (fz_context *fz, fz_output *output), (fz, output)) \
    DO(fz_write_zip_entry, (fz_context *fz, fz_zip_writer *zip, const char *name, fz_buffer *buf, int compress), (fz, zip, name, buf, compress)) \
    DO(fz_close_zip_writer, (fz_context *fz, fz_zip_writer *zip), (fz, zip)) \
    GET(fz_output *, fz_new_output_with_path, (fz_context *fz, const char *filename, int append), (fz, filename, append)) \
    GET(int, fz_count_archive_entries, (fz_context *fz, fz_archive *arch), (fz, arch)) \
    GET(const char *, fz_list_archive_entry, (fz_context *fz, fz_archive *arch, int idx), (fz, arch, idx)) \
    GET(fz_device *, fz_begin_page, (fz_context *fz, fz_document_writer *wri, fz_rect mediabox), (fz, wri, mediabox)) \
    DO(pdf_layer_config_ui_info, (fz_context *fz, pdf_document *doc, int ui, pdf_layer_config_ui *info), (fz, doc, ui, info)) \
    DO(pdf_toggle_layer_config_ui, (fz_context *fz, pdf_document *doc, int ui), (fz, doc, ui)) \
    DO(pdf_set_page_labels, (fz_context *fz, pdf_document *doc, int index, pdf_page_label_style style, const char *prefix, int start), (fz, doc, index, style, prefix, start)) \
    DO(pdf_delete_page_labels, (fz_context *fz, pdf_document *doc, int index), (fz, doc, index)) \
    DO(pdf_page_label, (fz_context *fz, pdf_document *doc, int page, char *buf, size_t size), (fz, doc, page, buf, size)) \
    DO(fz_set_metadata, (fz_context *fz, fz_document *doc, const char *key, const char *value), (fz, doc, key, value)) \
    GET(int, fz_lookup_metadata, (fz_context *fz, fz_document *doc, const char *key, char *buf, size_t size), (fz, doc, key, buf, size)) \
    GET(pdf_obj *, pdf_load_name_tree, (fz_context *fz, pdf_document *doc, pdf_obj *which), (fz, doc, which)) \
    GET(int, pdf_is_embedded_file, (fz_context *fz, pdf_obj *fs), (fz, fs)) \
    DO(pdf_get_filespec_params, (fz_context *fz, pdf_obj *fs, pdf_filespec_params *out), (fz, fs, out)) \
    GET(fz_buffer *, pdf_load_embedded_file_contents, (fz_context *fz, pdf_obj *fs), (fz, fs)) \
    DO(pdf_parse_default_appearance, (fz_context *fz, const char *da, const char **font, float *size, int *n, float *color), (fz, da, font, size, n, color)) \
    GET(pdf_obj *, pdf_new_text_string, (fz_context *fz, const char *s), (fz, s)) \
    GET(const char *, pdf_to_text_string, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(const char *, pdf_dict_get_text_string, (fz_context *fz, pdf_obj *dict, pdf_obj *key), (fz, dict, key)) \
    GET(int, pdf_signature_is_signed, (fz_context *fz, pdf_document *doc, pdf_obj *field), (fz, doc, field)) \
    GET(int, pdf_find_version_for_obj, (fz_context *fz, pdf_document *doc, pdf_obj *obj), (fz, doc, obj)) \
    GET(int, pdf_count_versions, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(int, pdf_count_unsaved_versions, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(size_t, pdf_signature_contents, (fz_context *fz, pdf_document *doc, pdf_obj *field, char **contents), (fz, doc, field, contents)) \
    GET(fz_stream *, pdf_signature_hash_bytes, (fz_context *fz, pdf_document *doc, pdf_obj *field), (fz, doc, field)) \
    GET(int, pdf_signature_incremental_change_since_signing, (fz_context *fz, pdf_document *doc, pdf_obj *signature), (fz, doc, signature)) \
    GET(fz_display_list *, pdf_signature_appearance_signed, (fz_context *fz, fz_rect rect, fz_text_language lang, fz_image *img, const char *left_text, const char *right_text, int include_logo), (fz, rect, lang, img, left_text, right_text, include_logo)) \
    DO(pdf_sign_signature_with_appearance, (fz_context *fz, pdf_annot *widget, pdf_pkcs7_signer *signer, int64_t date, fz_display_list *disp_list), (fz, widget, signer, date, disp_list)) \
    GET(int64_t, pdf_to_int64, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_count_layer_config_ui, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(fz_link *, pdf_create_link, (fz_context *fz, pdf_page *page, fz_rect bbox, const char *uri), (fz, page, bbox, uri)) \
    GET(fz_link *, fz_load_links, (fz_context *fz, fz_page *page), (fz, page)) \
    GET(pdf_mark_bits *, pdf_new_mark_bits, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(int, pdf_is_name, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_is_stream, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_is_string, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    DO(pdf_dirty_obj, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    DO(pdf_sync_open_pages, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(int, pdf_lookup_page_number, (fz_context *fz, pdf_document *doc, pdf_obj *pageobj), (fz, doc, pageobj)) \
    GET(pdf_obj *, pdf_dict_gets, (fz_context *fz, pdf_obj *obj, const char *key), (fz, obj, key)) \
    DO(fz_clear_pixmap, (fz_context *fz, fz_pixmap *pix), (fz, pix)) \
    DO(fz_invert_pixmap_luminance, (fz_context *fz, fz_pixmap *pix), (fz, pix)) \
    DO(fz_tint_pixmap, (fz_context *fz, fz_pixmap *pix, int black, int white), (fz, pix, black, white)) \
    DO(fz_feed_search, (fz_context *fz, fz_search *search, fz_stext_page *page, int seq), (fz, search, page, seq)) \
    GET(fz_pixmap *, fz_new_pixmap_with_bbox_and_data, (fz_context *fz, fz_colorspace *cs, fz_irect rect, fz_separations *seps, int alpha, unsigned char *samples), (fz, cs, rect, seps, alpha, samples)) \
    GET(fz_search *, fz_new_search, (fz_context *fz, const char *needle, fz_search_options options), (fz, needle, options)) \
    GET(fz_search_result, fz_search_forwards, (fz_context *fz, fz_search *search), (fz, search)) \
    GET(fz_stext_page *, fz_new_stext_page_from_display_list, (fz_context *fz, fz_display_list *list, const fz_stext_options *options), (fz, list, options)) \
    GET(char *, fz_copy_selection, (fz_context *fz, fz_stext_page *page, fz_point a, fz_point b, int crlf), (fz, page, a, b, crlf)) \
    GET(fz_buffer *, fz_new_buffer_from_image_as_png, (fz_context *fz, fz_image *image, fz_color_params params), (fz, image, params)) \
    GET(fz_font *, fz_new_base14_font, (fz_context *fz, const char *name), (fz, name)) \
    GET(int, fz_encode_character, (fz_context *fz, fz_font *font, int unicode), (fz, font, unicode)) \
    GET(float, fz_advance_glyph, (fz_context *fz, fz_font *font, int glyph, int wmode), (fz, font, glyph, wmode)) \
    GET(pdf_obj *, pdf_resolve_indirect, (fz_context *fz, pdf_obj *ref), (fz, ref)) \
    GET(int, pdf_array_len, (fz_context *fz, pdf_obj *array), (fz, array)) \
    GET(pdf_obj *, pdf_array_get, (fz_context *fz, pdf_obj *array, int i), (fz, array, i)) \
    DO(pdf_array_delete, (fz_context *fz, pdf_obj *array, int i), (fz, array, i)) \
    GET(pdf_obj *, pdf_new_name, (fz_context *fz, const char *str), (fz, str)) \
    GET(pdf_obj *, pdf_button_field_on_state, (fz_context *fz, pdf_obj *field), (fz, field)) \
    GET(int, pdf_field_type, (fz_context *fz, pdf_obj *field), (fz, field)) \
    GET(int, pdf_update_open_pages, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(char *, pdf_sprint_obj, (fz_context *fz, char *buf, size_t cap, size_t *len, pdf_obj *obj, int tight, int ascii), (fz, buf, cap, len, obj, tight, ascii)) \
    GET(char *, pdf_load_field_name, (fz_context *fz, pdf_obj *field), (fz, field)) \
    GET(const char *, pdf_field_value, (fz_context *fz, pdf_obj *field), (fz, field)) \
    GET(pdf_obj *, pdf_lookup_field, (fz_context *fz, pdf_obj *form, const char *name), (fz, form, name)) \
    GET(int, pdf_set_field_value, (fz_context *fz, pdf_document *doc, pdf_obj *field, const char *text, int ignore_trigger_events), (fz, doc, field, text, ignore_trigger_events)) \
    GET(const char *, pdf_to_name, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(pdf_obj *, pdf_dict_getp, (fz_context *fz, pdf_obj *obj, const char *path), (fz, obj, path)) \
    GET(int, pdf_annot_has_author, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(const char *, pdf_annot_author, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int64_t, pdf_annot_modification_date, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int64_t, pdf_annot_creation_date, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_has_default_appearance, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(const char *, pdf_annot_contents, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(enum pdf_widget_type, pdf_widget_type, (fz_context *fz, pdf_annot *widget), (fz, widget)) \
    GET(int, pdf_choice_widget_options, (fz_context *fz, pdf_annot *widget, int exportval, const char *opts[]), (fz, widget, exportval, opts)) \
    GET(int, pdf_widget_is_readonly, (fz_context *fz, pdf_annot *widget), (fz, widget)) \
    GET(int, pdf_field_flags, (fz_context *fz, pdf_obj *field), (fz, field)) \
    GET(const char *, pdf_annot_field_value, (fz_context *fz, pdf_annot *widget), (fz, widget)) \
    GET(fz_display_list *, pdf_new_display_list_from_annot, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_page *, fz_load_page, (fz_context *fz, fz_document *doc, int number), (fz, doc, number)) \
    GET(fz_rect, fz_bound_page, (fz_context *fz, fz_page *page), (fz, page)) \
    GET(fz_display_list *, fz_new_display_list, (fz_context *fz, fz_rect mediabox), (fz, mediabox)) \
    GET(fz_device *, fz_new_list_device, (fz_context *fz, fz_display_list *list), (fz, list)) \
    GET(fz_stext_page *, fz_new_stext_page, (fz_context *fz, fz_rect mediabox), (fz, mediabox)) \
    GET(fz_device *, fz_new_stext_device, (fz_context *fz, fz_stext_page *page, const fz_stext_options *options), (fz, page, options)) \
    GET(fz_stext_page *, fz_new_stext_page_from_page, (fz_context *fz, fz_page *page, const fz_stext_options *options), (fz, page, options)) \
    GET(char *, fz_copy_rectangle, (fz_context *fz, fz_stext_page *page, fz_rect area, int crlf), (fz, page, area, crlf)) \
    GET(fz_outline_iterator *, fz_new_outline_iterator, (fz_context *fz, fz_document *doc), (fz, doc)) \
    GET(fz_outline_item *, fz_outline_iterator_item, (fz_context *fz, fz_outline_iterator *iter), (fz, iter)) \
    GET(int, fz_outline_iterator_next, (fz_context *fz, fz_outline_iterator *iter), (fz, iter)) \
    GET(int, fz_outline_iterator_down, (fz_context *fz, fz_outline_iterator *iter), (fz, iter)) \
    GET(int, fz_outline_iterator_up, (fz_context *fz, fz_outline_iterator *iter), (fz, iter)) \
    GET(fz_location, fz_resolve_link, (fz_context *fz, fz_document *doc, const char *uri, float *x, float *y), (fz, doc, uri, x, y)) \
    GET(int, fz_page_number_from_location, (fz_context *fz, fz_document *doc, fz_location loc), (fz, doc, loc)) \
    GET(pdf_annot *, pdf_create_annot, (fz_context *fz, pdf_page *page, enum pdf_annot_type type), (fz, page, type)) \
    GET(pdf_annot *, pdf_create_annot_raw, (fz_context *fz, pdf_page *page, enum pdf_annot_type type), (fz, page, type)) \
    GET(enum pdf_annot_type, pdf_annot_type, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_rect, pdf_annot_rect, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_rect, pdf_bound_annot, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(float, pdf_annot_border_width, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_ink_list_count, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_ink_list_stroke_count, (fz_context *fz, pdf_annot *annot, int i), (fz, annot, i)) \
    GET(fz_point, pdf_annot_ink_list_stroke_vertex, (fz_context *fz, pdf_annot *annot, int i, int k), (fz, annot, i, k)) \
    GET(int, pdf_annot_has_vertices, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_vertex_count, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_point, pdf_annot_vertex, (fz_context *fz, pdf_annot *annot, int i), (fz, annot, i)) \
    GET(int, pdf_annot_has_quad_points, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_quad_point_count, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_quad, pdf_annot_quad_point, (fz_context *fz, pdf_annot *annot, int i), (fz, annot, i)) \
    GET(pdf_obj *, pdf_annot_stamp_image_obj, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(pdf_page *, pdf_load_page, (fz_context *fz, pdf_document *doc, int number), (fz, doc, number)) \
    GET(fz_rect, pdf_bound_page, (fz_context *fz, pdf_page *page, fz_box_type box), (fz, page, box)) \
    GET(int, pdf_count_pages, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(int, pdf_redact_page, (fz_context *fz, pdf_document *doc, pdf_page *page, pdf_redact_options *opts), (fz, doc, page, opts)) \
    GET(pdf_obj *, pdf_lookup_page_obj, (fz_context *fz, pdf_document *doc, int number), (fz, doc, number)) \
    GET(pdf_obj *, pdf_add_page, (fz_context *fz, pdf_document *doc, fz_rect mediabox, int rotate, pdf_obj *resources, fz_buffer *contents), (fz, doc, mediabox, rotate, resources, contents)) \
    GET(pdf_obj *, pdf_trailer, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(pdf_obj *, pdf_new_dict, (fz_context *fz, pdf_document *doc, int capacity), (fz, doc, capacity)) \
    GET(pdf_obj *, pdf_add_new_dict, (fz_context *fz, pdf_document *doc, int capacity), (fz, doc, capacity)) \
    GET(pdf_obj *, pdf_new_array, (fz_context *fz, pdf_document *doc, int capacity), (fz, doc, capacity)) \
    GET(pdf_obj *, pdf_new_indirect, (fz_context *fz, pdf_document *doc, int64_t num, int gen), (fz, doc, num, gen)) \
    GET(pdf_obj *, pdf_deep_copy_obj, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_is_dict, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_objcmp, (fz_context *fz, pdf_obj *a, pdf_obj *b), (fz, a, b)) \
    GET(int, pdf_name_eq, (fz_context *fz, pdf_obj *a, pdf_obj *b), (fz, a, b)) \
    GET(int, pdf_to_int, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_dict_len, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(pdf_obj *, pdf_dict_get_key, (fz_context *fz, pdf_obj *obj, int i), (fz, obj, i)) \
    GET(pdf_obj *, pdf_dict_get_val, (fz_context *fz, pdf_obj *obj, int i), (fz, obj, i)) \
    GET(pdf_obj *, pdf_dict_get, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(pdf_obj *, pdf_dict_get_inheritable, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(pdf_obj *, pdf_dict_put_dict, (fz_context *fz, pdf_obj *obj, pdf_obj *key, int capacity), (fz, obj, key, capacity)) \
    GET(pdf_obj *, pdf_dict_put_array, (fz_context *fz, pdf_obj *obj, pdf_obj *key, int capacity), (fz, obj, key, capacity)) \
    GET(const char *, pdf_dict_get_name, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(float, pdf_dict_get_real, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(fz_rect, pdf_dict_get_rect, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(fz_rect, pdf_dict_get_inheritable_rect, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(pdf_document *, pdf_create_document, (fz_context *fz), (fz)) \
    GET(pdf_document *, pdf_open_document, (fz_context *fz, const char *path), (fz, path)) \
    GET(pdf_document *, pdf_open_document_with_stream, (fz_context *fz, fz_stream *stream), (fz, stream)) \
    GET(int, pdf_needs_password, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(pdf_graft_map *, pdf_new_graft_map, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(pdf_obj *, pdf_graft_mapped_object, (fz_context *fz, pdf_graft_map *map, pdf_obj *obj), (fz, map, obj)) \
    GET(fz_image *, fz_new_image_from_file, (fz_context *fz, const char *path), (fz, path)) \
    GET(fz_image *, fz_new_image_from_buffer, (fz_context *fz, fz_buffer *buffer), (fz, buffer)) \
    GET(fz_pixmap *, fz_get_pixmap_from_image, (fz_context *fz, fz_image *image, const fz_irect *subarea, fz_matrix *ctm, int *w, int *h), (fz, image, subarea, ctm, w, h)) \
    GET(fz_pixmap *, fz_convert_pixmap, (fz_context *fz, const fz_pixmap *pix, fz_colorspace *cs, fz_colorspace *prf, fz_default_colorspaces *default_cs, fz_color_params params, int keep_alpha), (fz, pix, cs, prf, default_cs, params, keep_alpha)) \
    GET(fz_image *, fz_new_image_from_pixmap, (fz_context *fz, fz_pixmap *pix, fz_image *mask), (fz, pix, mask)) \
    GET(fz_pixmap *, fz_new_pixmap, (fz_context *fz, fz_colorspace *cs, int w, int h, fz_separations *seps, int alpha), (fz, cs, w, h, seps, alpha)) \
    GET(fz_stream *, fz_open_memory, (fz_context *fz, const unsigned char *data, size_t len), (fz, data, len)) \
    GET(fz_buffer *, fz_new_buffer, (fz_context *fz, size_t capacity), (fz, capacity)) \
    GET(fz_buffer *, fz_new_buffer_from_copied_data, (fz_context *fz, const unsigned char *data, size_t len), (fz, data, len)) \
    GET(fz_buffer *, fz_new_buffer_from_data, (fz_context *fz, unsigned char *data, size_t len), (fz, data, len)) \
    GET(fz_stream *, fz_open_buffer, (fz_context *fz, fz_buffer *buf), (fz, buf)) \
    GET(fz_output *, fz_new_output_with_buffer, (fz_context *fz, fz_buffer *buf), (fz, buf)) \
    GET(fz_pixmap *, fz_new_pixmap_with_bbox, (fz_context *fz, fz_colorspace *cs, fz_irect bbox, fz_separations *seps, int alpha), (fz, cs, bbox, seps, alpha)) \
    DO(fz_register_document_handlers, (fz_context *fz), (fz)) \
    DO(fz_set_user_css, (fz_context *fz, const char *text), (fz, text)) \
    GET(fz_document *, open_document_sharing_delete, (fz_context *fz, const char *filename), (fz, filename)) \
    GET(fz_document *, fz_open_document_with_stream, (fz_context *fz, const char *magic, fz_stream *stream), (fz, magic, stream)) \
    GET(int, fz_needs_password, (fz_context *fz, fz_document *doc), (fz, doc)) \
    GET(int, fz_authenticate_password, (fz_context *fz, fz_document *doc, const char *password), (fz, doc, password)) \
    GET(int, fz_is_document_reflowable, (fz_context *fz, fz_document *doc), (fz, doc)) \
    DO(fz_layout_document, (fz_context *fz, fz_document *doc, float w, float h, float em), (fz, doc, w, h, em)) \
    GET(fz_device *, fz_new_draw_device, (fz_context *fz, fz_matrix ctm, fz_pixmap *pix), (fz, ctm, pix))

#define TPZ_DECLARE_DO(f, params, args) int tpz_##f params;
#define TPZ_DECLARE_GET(T, f, params, args) int tpz_##f(TPZ_ARGS params, T *out);
TPZ_CALLS(TPZ_DECLARE_DO, TPZ_DECLARE_GET)

/* A glyph drawn on a page: its font, glyph (-1 for a character that continues the one
 * before, as in a ligature) and character, and its origin */
typedef struct tpz_glyph {
    fz_font *font;
    int gid;
    int ucs;
    fz_point origin;
} tpz_glyph;

/* The first `max` glyphs `dl` draws with their origin in `area`, in drawing order; sets
 * `count`. 0 on success, -1 if it threw. Fonts aren't kept. */
int tpz_glyphs_in(fz_context *fz, fz_display_list *dl, fz_rect area, tpz_glyph *out, int max, int *count);

/* The program `font` was loaded from, which its bitfields hide from Zig; not a reference */
fz_buffer *tpz_font_buffer(fz_font *font);

/* The family `font`'s program names, "" if none; not a copy */
const char *tpz_font_family(fz_font *font);

/* Pixel dimensions of `image`, which its bitfields hide from Zig */
void tpz_image_size(fz_image *image, int *w, int *h);

/* Fields of fz_text_span hidden from Zig by its bitfields */
typedef struct tpz_text_span {
    fz_matrix trm;
    const fz_text_item *items;
    int len;
    const fz_text_span *next;
} tpz_text_span;

tpz_text_span tpz_text_span_info(const fz_text_span *span);

/* Fail with `msg`, as if MuPDF threw it; returns -1 */
int tpz_fail(fz_context *fz, const char *msg);

#ifdef __cplusplus
}
#endif

#endif /* TPZ_MUPDF_SHIM_H */
