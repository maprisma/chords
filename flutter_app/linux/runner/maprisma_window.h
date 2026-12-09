// Shared by the Maprisma Flutter runners (canonical copy: maprisma-kit/runner; copy it into
// linux/runner/ next to desktop_session.h and keep it byte-identical, tools/check-runner.py checks).
// Window size helpers of the maprisma-app rules (rule 5a) and the live header-bar colours.
// Everything is static inline: a runner that uses only some helpers still builds with
// -Wall -Werror. Valid C and C++.
//
// The FlValue helpers (maprisma_window_geometry, maprisma_hex_arg) need <flutter_linux/flutter_linux.h>;
// define MAPRISMA_WINDOW_NO_FLUTTER before including this header to leave them out.
#ifndef MAPRISMA_WINDOW_H_
#define MAPRISMA_WINDOW_H_

#include <gtk/gtk.h>
#include <string.h>

#include "desktop_session.h"

#ifndef MAPRISMA_WINDOW_NO_FLUTTER
#include <flutter_linux/flutter_linux.h>
#endif

// The monitor the window is on, else the largest one (the window is not placed yet).
static inline GdkMonitor* maprisma_size_monitor(GtkWindow* window) {
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(window));
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  if (gdk_window != NULL && gtk_widget_get_mapped(GTK_WIDGET(window))) {
    GdkMonitor* at = gdk_display_get_monitor_at_window(display, gdk_window);
    if (at != NULL) return at;
  }
  GdkMonitor* best = NULL;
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

// "size" [width, height]: the saved size, at most the screen's work area, at least
// min_width x min_height (the smallest window the app's layout supports).
static inline void maprisma_resize_clamped(GtkWindow* window, gint width, gint height, gint min_width,
                                           gint min_height) {
  GdkMonitor* monitor = maprisma_size_monitor(window);
  if (monitor != NULL) {
    GdkRectangle area;
    gdk_monitor_get_workarea(monitor, &area);
    if (area.width > 0) width = MIN(width, area.width);
    if (area.height > 0) height = MIN(height, area.height);
  }
  gtk_window_resize(window, MAX(width, min_width), MAX(height, min_height));
}

// The window's size and whether it is the user's own: shown and neither maximised, full screen
// nor tiled. Every GDK tiled flag counts (KDE and COSMIC report a half-screen snap as
// TOP/RIGHT/BOTTOM/LEFT_TILED without TILED), so a snapped size is never saved as the user's.
// Hyprland reports every window as maximised and tiled, floating ones too: there only full
// screen means the size isn't the user's.
static inline gboolean maprisma_window_size(GtkWindow* window, gint* width, gint* height) {
  gint w = 0, h = 0;
  gtk_window_get_size(window, &w, &h);
  if (width != NULL) *width = w;
  if (height != NULL) *height = h;
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window));
  guint state = gdk_window != NULL ? (guint)gdk_window_get_state(gdk_window) : 0u;
  guint tiled = (guint)GDK_WINDOW_STATE_TILED | (guint)GDK_WINDOW_STATE_TOP_TILED |
                (guint)GDK_WINDOW_STATE_RIGHT_TILED | (guint)GDK_WINDOW_STATE_BOTTOM_TILED |
                (guint)GDK_WINDOW_STATE_LEFT_TILED;
  guint busy = (guint)GDK_WINDOW_STATE_FULLSCREEN |
               (maprisma_on_hyprland() ? 0u : ((guint)GDK_WINDOW_STATE_MAXIMIZED | tiled));
  return gtk_widget_get_visible(GTK_WIDGET(window)) && (state & busy) == 0;
}

// GTK draws the header bar with the GTK theme's colours, read once at start (colors.css that
// Maprisma Theme writes): a theme changed while the window is open would leave the old colours
// in it. So the header takes the palette's background, text and border ("#rrggbb") from Dart,
// which re-reads the look while running, through a CSS provider of its own.
static inline void maprisma_set_header_colors(const gchar* bg, const gchar* fg, const gchar* border) {
  static GtkCssProvider* provider = NULL;
  GdkScreen* screen = gdk_screen_get_default();
  if (screen == NULL) return;
  if (provider == NULL) {
    provider = gtk_css_provider_new();
    gtk_style_context_add_provider_for_screen(screen, GTK_STYLE_PROVIDER(provider),
                                              GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
  }
  gchar* css = g_strdup_printf(
      "headerbar, headerbar:backdrop, .titlebar, .titlebar:backdrop {"
      " background: %s; background-image: none; color: %s;"
      " border-color: %s; box-shadow: none; }"
      " headerbar .title, headerbar button, headerbar button image {"
      " color: %s; }"
      " headerbar:backdrop .title, headerbar:backdrop button { color: alpha(%s, 0.7); }",
      bg, fg, border, fg, fg);
  gtk_css_provider_load_from_data(provider, css, -1, NULL);
  g_free(css);
}

#ifndef MAPRISMA_WINDOW_NO_FLUTTER

// "geometry": {width, height, free} (see maprisma_window_size).
static inline FlValue* maprisma_window_geometry(GtkWindow* window) {
  gint width = 0, height = 0;
  gboolean is_free = maprisma_window_size(window, &width, &height);
  FlValue* map = fl_value_new_map();
  fl_value_set_string_take(map, "width", fl_value_new_int(width));
  fl_value_set_string_take(map, "height", fl_value_new_int(height));
  fl_value_set_string_take(map, "free", fl_value_new_bool(is_free));
  return map;
}

// The "#rrggbb" string under key in a map argument, or NULL.
static inline const gchar* maprisma_hex_arg(FlValue* map, const gchar* key) {
  FlValue* v = fl_value_lookup_string(map, key);
  if (v == NULL || fl_value_get_type(v) != FL_VALUE_TYPE_STRING) return NULL;
  const gchar* s = fl_value_get_string(v);
  if (strlen(s) != 7 || s[0] != '#') return NULL;
  for (int i = 1; i < 7; i++) {
    if (!g_ascii_isxdigit(s[i])) return NULL;
  }
  return s;
}

#endif  // MAPRISMA_WINDOW_NO_FLUTTER

#endif  // MAPRISMA_WINDOW_H_
