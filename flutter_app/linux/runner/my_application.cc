#include "my_application.h"

#include "desktop_session.h"

#include <flutter_linux/flutter_linux.h>
#include <glib/gstdio.h>
#include <string.h>
#include <unistd.h>

#include "flutter/generated_plugin_registrant.h"

// Maprisma Chords' window: one instance (com.maprisma.Chords; a second start shows
// the first window), a header bar titled "Maprisma Chords", and the
// "maprisma-chords/window" channel: "titlebar" (dark or light, as the desktop's palette)
// and, to Dart, "open" with a second start's words. `--toggle` (the bar icon, Maprisma Shell,
// the Launcher) hides the window when it is shown (in front or not) and shows it otherwise.
// Dart calls "hide" (Esc on the main page), "size" (the saved size), "geometry", "title" and
// "busy": while an import runs, the close button hides the window instead of quitting (rule 6:
// closing never drops work silently). "guard": the close button only sends "close-request" to
// Dart, which decides and then calls "close" (hide while busy, else quit).

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlMethodChannel* window_channel;
  gboolean busy;
  gboolean guard;
  // "close" from Dart: the next delete-event is ours (the guard stays on for later closes).
  gboolean closing;
  // The window exists but its first frame hasn't come; a --toggle then flips whether it
  // shows at the first frame instead of showing an unrendered window.
  gboolean starting;
  gboolean hide_on_first_frame;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// The window, also while hidden (gtk_application_get_active_window skips none of them).
static GtkWindow* main_window(GApplication* application) {
  GList* windows = gtk_application_get_windows(GTK_APPLICATION(application));
  return windows == nullptr ? nullptr : GTK_WINDOW(windows->data);
}

// --- the window's size (Maprisma layout rule 5a) ---------------------------------

// The monitor the window is on, else the largest one (the window is not placed yet).
static GdkMonitor* size_monitor(GtkWindow* window) {
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  if (gdk_window != nullptr && gtk_widget_get_mapped(GTK_WIDGET(window))) {
    GdkMonitor* at = gdk_display_get_monitor_at_window(display, gdk_window);
    if (at != nullptr) return at;
  }
  GdkMonitor* best = nullptr;
  gint best_area = 0;
  for (gint i = 0; i < gdk_display_get_n_monitors(display); i++) {
    GdkMonitor* monitor = gdk_display_get_monitor(display, i);
    GdkRectangle area;
    gdk_monitor_get_workarea(monitor, &area);
    if (area.width * area.height > best_area) {
      best = monitor;
      best_area = area.width * area.height;
    }
  }
  return best;
}

// "size" [width, height]: the saved size, at most the screen's work area, at least 420 x 320.
static void resize_clamped(GtkWindow* window, gint width, gint height) {
  GdkMonitor* monitor = size_monitor(window);
  if (monitor != nullptr) {
    GdkRectangle area;
    gdk_monitor_get_workarea(monitor, &area);
    if (area.width > 0) width = MIN(width, area.width);
    if (area.height > 0) height = MIN(height, area.height);
  }
  gtk_window_resize(window, MAX(width, 420), MAX(height, 320));
}

// "geometry": {width, height, free}; free = shown and neither maximized, fullscreen nor tiled
// (only a size the user gave it is saved).
static FlValue* window_geometry(GtkWindow* window) {
  gint width = 0, height = 0;
  gtk_window_get_size(window, &width, &height);
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  GdkWindowState state = gdk_window != nullptr ? gdk_window_get_state(gdk_window) : (GdkWindowState)0;
  // Hyprland reports every window as maximised and tiled, floating ones too: there only full
  // screen means the size isn't the user's (the maprisma-app rule).
  GdkWindowState tiled = (GdkWindowState)(GDK_WINDOW_STATE_TILED | GDK_WINDOW_STATE_TOP_TILED |
      GDK_WINDOW_STATE_RIGHT_TILED | GDK_WINDOW_STATE_BOTTOM_TILED | GDK_WINDOW_STATE_LEFT_TILED);
  GdkWindowState busy = (GdkWindowState)(GDK_WINDOW_STATE_FULLSCREEN |
      (maprisma_on_hyprland() ? 0 : (GDK_WINDOW_STATE_MAXIMIZED | tiled)));
  gboolean free = gtk_widget_get_visible(GTK_WIDGET(window)) && (state & busy) == 0;
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "width", fl_value_new_int(width));
  fl_value_set_string_take(map, "height", fl_value_new_int(height));
  fl_value_set_string_take(map, "free", fl_value_new_bool(free));
  return map;
}

// --- the header bar's colours ----------------------------------------------------

// "#rrggbb" or null.
static const gchar* hex_arg(FlValue* map, const gchar* key) {
  FlValue* v = fl_value_lookup_string(map, key);
  if (v == nullptr || fl_value_get_type(v) != FL_VALUE_TYPE_STRING) return nullptr;
  const gchar* s = fl_value_get_string(v);
  if (strlen(s) != 7 || s[0] != '#') return nullptr;
  for (int i = 1; i < 7; i++) {
    if (!g_ascii_isxdigit(s[i])) return nullptr;
  }
  return s;
}

// GTK draws the header bar with the GTK theme's colours, read once at start (colors.css written
// by kde-gtk-config, COSMIC Settings or Maprisma Theme): a theme changed while the window is
// open, or an in-app appearance/skin switch, would otherwise leave stale colours in it.
static void set_header_colors(const gchar* bg, const gchar* fg, const gchar* border) {
  static GtkCssProvider* provider = nullptr;
  GdkScreen* screen = gdk_screen_get_default();
  if (screen == nullptr) return;
  if (provider == nullptr) {
    provider = gtk_css_provider_new();
    gtk_style_context_add_provider_for_screen(screen, GTK_STYLE_PROVIDER(provider),
                                              GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  }
  g_autofree gchar* css = g_strdup_printf(
      "headerbar, headerbar:backdrop, .titlebar, .titlebar:backdrop {"
      " background: %s; background-image: none; color: %s;"
      " border-color: %s; box-shadow: none; }"
      " headerbar .title, headerbar button, headerbar button image {"
      " color: %s; }"
      " headerbar:backdrop .title, headerbar:backdrop button { color: alpha(%s, 0.7); }",
      bg, fg, border, fg, fg);
  gtk_css_provider_load_from_data(provider, css, -1, nullptr);
}

static void window_call_cb(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data) {
  g_autoptr(FlMethodResponse) response = nullptr;
  const gchar* name = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  if (g_strcmp0(name, "titlebar") == 0) {
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_BOOL) {
      g_object_set(gtk_settings_get_default(), "gtk-application-prefer-dark-theme",
                   fl_value_get_bool(args), nullptr);
    } else if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      // {dark, background, foreground, border}: light/dark and the header's own colours.
      FlValue* dark = fl_value_lookup_string(args, "dark");
      if (dark != nullptr && fl_value_get_type(dark) == FL_VALUE_TYPE_BOOL) {
        g_object_set(gtk_settings_get_default(), "gtk-application-prefer-dark-theme",
                     fl_value_get_bool(dark), nullptr);
      }
      const gchar* bg = hex_arg(args, "background");
      const gchar* fg = hex_arg(args, "foreground");
      const gchar* border = hex_arg(args, "border");
      if (bg != nullptr && fg != nullptr) set_header_colors(bg, fg, border != nullptr ? border : bg);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(name, "hide") == 0) {
    // Esc on the main page: hidden as by --toggle; running jobs go on.
    GtkWindow* window = main_window(g_application_get_default());
    if (window != nullptr) gtk_widget_hide(GTK_WIDGET(window));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(name, "size") == 0) {
    GtkWindow* window = main_window(g_application_get_default());
    if (window != nullptr && args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_LIST &&
        fl_value_get_length(args) == 2 &&
        fl_value_get_type(fl_value_get_list_value(args, 0)) == FL_VALUE_TYPE_INT &&
        fl_value_get_type(fl_value_get_list_value(args, 1)) == FL_VALUE_TYPE_INT) {
      resize_clamped(window, (gint)fl_value_get_int(fl_value_get_list_value(args, 0)),
                     (gint)fl_value_get_int(fl_value_get_list_value(args, 1)));
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(name, "busy") == 0) {
    MyApplication* self = MY_APPLICATION(user_data);
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_BOOL) self->busy = fl_value_get_bool(args);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(name, "guard") == 0) {
    MyApplication* self = MY_APPLICATION(user_data);
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_BOOL) self->guard = fl_value_get_bool(args);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(name, "close") == 0) {
    // Dart has dealt with it (size saved, page reset): close as the button does without the
    // guard, once; the guard stays on, so a window that only hid (busy) asks Dart again next time.
    MyApplication* self = MY_APPLICATION(user_data);
    self->closing = TRUE;
    GtkWindow* window = main_window(g_application_get_default());
    if (window != nullptr) gtk_window_close(window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(name, "title") == 0) {
    GtkWindow* window = main_window(g_application_get_default());
    if (window != nullptr && args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_STRING) {
      const gchar* title = fl_value_get_string(args);
      gtk_window_set_title(window, title);
      GtkWidget* bar = gtk_window_get_titlebar(window);
      if (bar != nullptr && GTK_IS_HEADER_BAR(bar)) gtk_header_bar_set_title(GTK_HEADER_BAR(bar), title);
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(name, "geometry") == 0) {
    GtkWindow* window = main_window(g_application_get_default());
    g_autoptr(FlValue) geometry = window != nullptr ? window_geometry(window) : fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(geometry));
  } else if (g_strcmp0(name, "clipboard") == 0) {
    // GTK3 clipboard fallback for Wayland/Linux browsers & file managers that
    // advertise text/uri-list or UTF-8 text when Flutter's Clipboard.getData
    // returns empty. Bounded at 4 MiB so an oversized clipboard never causes an
    // unbounded copy.
    // Known GTK3 limit: the wait_for_* calls buffer the whole selection before the size check
    // and have no deadline of ours. They spin a nested main loop (the window keeps drawing), Dart
    // gives up after 400 ms (window.dart → clipboardText), and this runs only on an explicit Paste
    // when Flutter's own clipboard read came back empty. An async rewrite (request_* + timeout)
    // needs a live paste test on Wayland/X11 first.
    constexpr gint kMaxClipboardBytes = 4 * 1024 * 1024;
    GtkClipboard* cb = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
    gboolean oversized = FALSE;
    g_autofree gchar* text = cb != nullptr ? gtk_clipboard_wait_for_text(cb) : nullptr;
    if (text != nullptr && strnlen(text, kMaxClipboardBytes + 1) > static_cast<size_t>(kMaxClipboardBytes)) {
      g_clear_pointer(&text, g_free);
      oversized = TRUE;
    }
    if (!oversized && (text == nullptr || *text == '\0') && cb != nullptr) {
      const char* targets[] = {"text/uri-list", "text/plain;charset=utf-8", "UTF8_STRING", "text/plain"};
      for (gsize i = 0; i < G_N_ELEMENTS(targets); i++) {
        GtkSelectionData* sdata = gtk_clipboard_wait_for_contents(cb, gdk_atom_intern_static_string(targets[i]));
        if (sdata != nullptr) {
          gint len = gtk_selection_data_get_length(sdata);
          const guchar* raw = gtk_selection_data_get_data(sdata);
          if (len > kMaxClipboardBytes) {
            g_clear_pointer(&text, g_free);
            oversized = TRUE;
          } else if (len > 0 && raw != nullptr) {
            g_free(text);
            text = g_strndup(reinterpret_cast<const gchar*>(raw), len);
          }
          gtk_selection_data_free(sdata);
          if (oversized || (text != nullptr && *text != '\0')) break;
        }
      }
    }
    g_autoptr(FlValue) val = (!oversized && text != nullptr && *text != '\0' &&
                              strnlen(text, kMaxClipboardBytes + 1) <= static_cast<size_t>(kMaxClipboardBytes) &&
                              g_utf8_validate(text, -1, nullptr))
        ? fl_value_new_string(text)
        : fl_value_new_null();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

// The close button: with the guard on Dart decides; while an import runs the window only hides
// (the import goes on); otherwise the app ends.
static gboolean delete_event_cb(GtkWidget* widget, GdkEvent* event, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->closing) {
    self->closing = FALSE;
    if (self->busy) {
      gtk_widget_hide(widget);
      return TRUE;
    }
    return FALSE;
  }
  if (self->guard && self->window_channel != nullptr) {
    gtk_widget_show(widget);
    gtk_window_present(GTK_WINDOW(widget));
    fl_method_channel_invoke_method(self->window_channel, "close-request", nullptr, nullptr, nullptr, nullptr);
    return TRUE;
  }
  if (self->busy) {
    gtk_widget_hide(widget);
    return TRUE;
  }
  return FALSE;
}

// --- the bar icon's pid file -------------------------------------------------------
// While the window is shown, $XDG_RUNTIME_DIR/maprisma-chords/window.pid holds "<pid> <start>"
// (start: field 22 of /proc/self/stat, so a reused pid doesn't count); hidden or ended: no file.
// The bar icon (bar/src/state.rs) draws itself in the accent while it names a running window.

static gchar* pid_file_path() {
  const gchar* runtime = g_getenv("XDG_RUNTIME_DIR");
  if (runtime == nullptr || runtime[0] != '/') return nullptr;
  return g_build_filename(runtime, "maprisma-chords", "window.pid", nullptr);
}

// Field 22 (starttime) of /proc/self/stat, counted after the last ')' (the name may hold any).
static guint64 own_start_time() {
  g_autofree gchar* stat = nullptr;
  if (!g_file_get_contents("/proc/self/stat", &stat, nullptr, nullptr)) return 0;
  const gchar* rest = strrchr(stat, ')');
  if (rest == nullptr) return 0;
  g_auto(GStrv) fields = g_strsplit_set(rest + 1, " \n", -1);
  gint n = 0;
  for (gchar** f = fields; *f != nullptr; f++) {
    if (**f == '\0') continue;
    if (n++ == 19) return g_ascii_strtoull(*f, nullptr, 10);
  }
  return 0;
}

static void window_mapped_cb(GtkWidget* widget, gpointer user_data) {
  g_autofree gchar* path = pid_file_path();
  guint64 start = own_start_time();
  if (path == nullptr || start == 0) return;
  g_autofree gchar* dir = g_path_get_dirname(path);
  if (g_mkdir_with_parents(dir, 0700) != 0) return;
  g_autofree gchar* line = g_strdup_printf("%d %" G_GUINT64_FORMAT "\n", (int)getpid(), start);
  g_file_set_contents(path, line, -1, nullptr);
}

static void window_unmapped_cb(GtkWidget* widget, gpointer user_data) {
  g_autofree gchar* path = pid_file_path();
  if (path != nullptr) g_unlink(path);
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  self->starting = FALSE;
  if (self->hide_on_first_frame) {
    // toggled off while starting: it stays hidden until the next toggle
    self->hide_on_first_frame = FALSE;
    return;
  }
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* existing = main_window(application);
  if (existing != nullptr && self->starting) {
    // still starting: it shows at its first frame
    self->hide_on_first_frame = FALSE;
    return;
  }
  if (existing != nullptr) {
    gtk_widget_show(GTK_WIDGET(existing));
    gtk_window_present(existing);
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->starting = TRUE;
  self->hide_on_first_frame = FALSE;
  // Maprisma Settings › App windows (window_style.dart): an RGBA window, so a see-through
  // background shows the desktop (Flutter paints the background itself).
  GdkVisual* rgba_visual = gdk_screen_get_rgba_visual(gtk_widget_get_screen(GTK_WIDGET(window)));
  if (rgba_visual != nullptr) {
    gtk_widget_set_visual(GTK_WIDGET(window), rgba_visual);
    gtk_widget_set_app_paintable(GTK_WIDGET(window), TRUE);
  }
  GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  gtk_widget_show(GTK_WIDGET(header_bar));
  gtk_header_bar_set_title(header_bar, "Maprisma Chords");
  gtk_header_bar_set_show_close_button(header_bar, TRUE);
  gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  gtk_window_set_title(window, "Maprisma Chords");
  gtk_window_set_default_size(window, 1180, 760);
  g_signal_connect(window, "delete-event", G_CALLBACK(delete_event_cb), self);
  g_signal_connect(window, "map", G_CALLBACK(window_mapped_cb), nullptr);
  g_signal_connect(window, "unmap", G_CALLBACK(window_unmapped_cb), nullptr);
  gtk_window_set_icon_name(window, APPLICATION_ID);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, "#000000");
  if (rgba_visual != nullptr) background_color.alpha = 0;
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  // Broaden desktop_drop's GTK3 drag-and-drop targets for Linux/Wayland
  // browsers: accept UTF-8 text/plain & text/uri-list (dropping UTF-16
  // text/x-moz-url which desktop_drop truncates at its first NUL byte) and
  // accept COPY | LINK | MOVE drag actions so dragging a YouTube link or tab
  // straight from Chrome/Brave/Firefox works reliably.
  static GtkTargetEntry drop_entries[] = {
      {const_cast<char*>("application/vnd.portal.filetransfer"), GTK_TARGET_OTHER_APP, 0},
      {const_cast<char*>("text/uri-list"), GTK_TARGET_OTHER_APP, 0},
      {const_cast<char*>("text/plain;charset=utf-8"), GTK_TARGET_OTHER_APP, 0},
      {const_cast<char*>("UTF8_STRING"), GTK_TARGET_OTHER_APP, 0},
      {const_cast<char*>("text/plain"), GTK_TARGET_OTHER_APP, 0},
      {const_cast<char*>("STRING"), GTK_TARGET_OTHER_APP, 0},
  };
  gtk_drag_dest_set(GTK_WIDGET(view), GTK_DEST_DEFAULT_ALL, drop_entries,
                    G_N_ELEMENTS(drop_entries),
                    static_cast<GdkDragAction>(GDK_ACTION_COPY | GDK_ACTION_LINK | GDK_ACTION_MOVE));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "maprisma-chords/window",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->window_channel, window_call_cb, self,
                                            nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name; --toggle is the runner's own.
  gboolean toggle = FALSE;
  g_autoptr(GPtrArray) words = g_ptr_array_new_with_free_func(g_free);
  for (gchar** arg = *arguments + 1; *arg != nullptr; arg++) {
    if (g_strcmp0(*arg, "--toggle") == 0) {
      toggle = TRUE;
    } else {
      g_ptr_array_add(words, g_strdup(*arg));
    }
  }
  g_ptr_array_add(words, nullptr);
  self->dart_entrypoint_arguments = g_strdupv((gchar**)words->pdata);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  if (g_application_get_is_remote(application)) {
    // A second start: the first one acts.
    if (toggle) {
      g_action_group_activate_action(G_ACTION_GROUP(application), "toggle", nullptr);
    } else if (g_strv_length(self->dart_entrypoint_arguments) > 0) {
      g_action_group_activate_action(G_ACTION_GROUP(application), "open",
                                     g_variant_new_strv(self->dart_entrypoint_arguments, -1));
    } else {
      g_application_activate(application);
    }
    *exit_status = 0;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// --toggle (the bar icon, the applet, Maprisma Shell): a shown window hides, in front or not (a
// click on the bar may take the focus first); a hidden or closed one is shown and brought up.
static void toggle_activated(GSimpleAction* action, GVariant* parameter, gpointer user_data) {
  GApplication* application = G_APPLICATION(user_data);
  MyApplication* self = MY_APPLICATION(user_data);
  GtkWindow* window = main_window(application);
  if (window != nullptr && self->starting) {
    // a click while the window is still starting closes it once it appears (and a second one
    // brings it back)
    self->hide_on_first_frame = !self->hide_on_first_frame;
    return;
  }
  if (window != nullptr && gtk_widget_get_visible(GTK_WIDGET(window))) {
    gtk_widget_hide(GTK_WIDGET(window));
    return;
  }
  g_application_activate(application);
}

// A second start's words go to Dart; the window comes up.
static void open_activated(GSimpleAction* action, GVariant* parameter, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  g_application_activate(G_APPLICATION(self));
  if (self->window_channel == nullptr || parameter == nullptr) return;
  g_autoptr(FlValue) list = fl_value_new_list();
  gsize n = 0;
  g_autofree const gchar** strv = g_variant_get_strv(parameter, &n);
  for (gsize i = 0; i < n; i++) fl_value_append_take(list, fl_value_new_string(strv[i]));
  fl_method_channel_invoke_method(self->window_channel, "open", list, nullptr, nullptr, nullptr);
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  g_autoptr(GSimpleAction) toggle = g_simple_action_new("toggle", nullptr);
  g_signal_connect(toggle, "activate", G_CALLBACK(toggle_activated), application);
  g_action_map_add_action(G_ACTION_MAP(application), G_ACTION(toggle));
  g_autoptr(GSimpleAction) open = g_simple_action_new("open", G_VARIANT_TYPE_STRING_ARRAY);
  g_signal_connect(open, "activate", G_CALLBACK(open_activated), application);
  g_action_map_add_action(G_ACTION_MAP(application), G_ACTION(open));
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // The bar icon goes back to plain.
  window_unmapped_cb(nullptr, nullptr);

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->window_channel);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_DEFAULT_FLAGS, nullptr));
}
