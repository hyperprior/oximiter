#include <gio/gio.h>
#include <stdint.h>
#include <string.h>

static GBytes *edited_note;

// A GTK text view supports system input methods without running a second
// toolkit in the reader. Neither the note nor the passage goes in argv.
int64_t ox_pdf_edit_note(const uint8_t *text, size_t length, const uint8_t *quote,
                         size_t quote_length, int32_t retry) {
    (void)quote;
    (void)quote_length;
    GError *error = NULL;
    GSubprocess *dialog = g_subprocess_new(G_SUBPROCESS_FLAGS_STDIN_PIPE | G_SUBPROCESS_FLAGS_STDOUT_PIPE,
        &error, "zenity", "--text-info", "--editable", "--width=520", "--height=320",
        "--ok-label=Save", retry ? "--title=Note not saved — check storage and try again" :
        "--title=Highlight note — type or use system dictation", NULL);
    if (!dialog) {
        int missing = g_error_matches(error, G_SPAWN_ERROR, G_SPAWN_ERROR_NOENT);
        g_error_free(error);
        return missing ? -2 : -3;
    }
    GBytes *input = g_bytes_new_static(text, length);
    gboolean ok = g_subprocess_communicate(dialog, input, NULL, &edited_note, NULL, NULL);
    g_bytes_unref(input);
    int status = ok && g_subprocess_get_if_exited(dialog) ? g_subprocess_get_exit_status(dialog) : -1;
    g_object_unref(dialog);
    if (status != 0) {
        g_clear_pointer(&edited_note, g_bytes_unref);
        return status == 1 ? -1 : -3;
    }
    return g_bytes_get_size(edited_note);
}

void ox_pdf_take_note(uint8_t *out, size_t length) {
    if (length) memcpy(out, g_bytes_get_data(edited_note, NULL), length);
    g_clear_pointer(&edited_note, g_bytes_unref);
}
