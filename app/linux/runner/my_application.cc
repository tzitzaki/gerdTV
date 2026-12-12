#include "my_application.h"

#include <flutter_linux/flutter_linux.h>

#include "flutter/generated_plugin_registrant.h"

#include <cstring>

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlMethodChannel* channel;  // "gerdtv/platform" (lib/platform/platform_bridge.dart)
  GtkWindow* window;         // the one window; a second activation (another launch) only brings it forward
  // gerdtv:// links (a browser opening gerdtv://play?…, the .desktop file's x-scheme-handler): one that comes before
  // Dart asked (takeLink) waits here; afterwards they go to Dart at once as "link". devices.dart sorts them.
  char* pending_link;
  gboolean dart_asked;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// The tray (Dart: lib/platform/tray.dart, the icon and menu through tray_manager): with the menu bar mode on
// (setTray(enabled)), closing the window hides it and playback goes on, but only while a tray host listens
// (a StatusNotifierWatcher on the session bus: KDE, most panels, GNOME with the AppIndicator extension); without one
// closing quits as before, so gerdTV is never left running invisibly. showWindow and quit serve the tray's menu.
// Debugging: `gdbus call --session -d org.freedesktop.DBus -o /org/freedesktop/DBus -m
// org.freedesktop.DBus.NameHasOwner org.kde.StatusNotifierWatcher` says whether a host is there.
static gboolean hide_on_close = FALSE;

static gboolean tray_host() {
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (bus == nullptr) return FALSE;
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner",
      g_variant_new("(s)", "org.kde.StatusNotifierWatcher"), G_VARIANT_TYPE("(b)"), G_DBUS_CALL_FLAGS_NONE, 500,
      nullptr, nullptr);
  gboolean owned = FALSE;
  if (reply != nullptr) g_variant_get(reply, "(b)", &owned);
  return owned;
}

// The window's close button: hide into the tray (TRUE stops the close) or close as usual.
static gboolean delete_event_cb(GtkWidget* window, GdkEvent* event, gpointer user_data) {
  if (!hide_on_close || !tray_host()) return FALSE;
  gtk_widget_hide(window);
  return TRUE;
}

// The "gerdtv/platform" channel on Linux: setLogo(name, png) sets the window icon (taskbar, Alt-Tab) for this run;
// Dart sends it again at every start. The .desktop file's icon stays whatever the package installed. setTray(enabled),
// showWindow and quit: the tray, above. takeLink: the gerdtv:// link gerdTV was started with, once (see open below).
// Debugging: a PNG GdkPixbuf can't read leaves the previous icon; nothing else happens.
static void method_call_cb(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  GtkWindow* window = self->window;
  g_autoptr(FlMethodResponse) response = nullptr;
  if (strcmp(fl_method_call_get_name(call), "setLogo") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    FlValue* png = fl_value_get_type(args) == FL_VALUE_TYPE_MAP
                       ? fl_value_lookup_string(args, "png")
                       : nullptr;
    if (png != nullptr && fl_value_get_type(png) == FL_VALUE_TYPE_UINT8_LIST) {
      g_autoptr(GdkPixbufLoader) loader = gdk_pixbuf_loader_new();
      gboolean ok = gdk_pixbuf_loader_write(loader, fl_value_get_uint8_list(png),
                                            fl_value_get_length(png), nullptr);
      ok = gdk_pixbuf_loader_close(loader, nullptr) && ok;  // always close
      if (ok) gtk_window_set_icon(window, gdk_pixbuf_loader_get_pixbuf(loader));
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(fl_method_call_get_name(call), "setTray") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    FlValue* on = fl_value_get_type(args) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(args, "enabled") : nullptr;
    hide_on_close = on != nullptr && fl_value_get_type(on) == FL_VALUE_TYPE_BOOL && fl_value_get_bool(on);
    g_autoptr(FlValue) host = fl_value_new_bool(tray_host());  // the response takes its own reference
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(host));
  } else if (strcmp(fl_method_call_get_name(call), "showWindow") == 0) {
    gtk_widget_show(GTK_WIDGET(window));
    gtk_window_present(window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(fl_method_call_get_name(call), "takeLink") == 0) {
    self->dart_asked = TRUE;
    g_autoptr(FlValue) link =
        self->pending_link != nullptr ? fl_value_new_string(self->pending_link) : fl_value_new_null();
    g_clear_pointer(&self->pending_link, g_free);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(link));
  } else if (strcmp(fl_method_call_get_name(call), "quit") == 0) {
    g_application_quit(G_APPLICATION(gtk_window_get_application(window)));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  // gerdTV runs once per user session: another launch activates this one, which brings its window forward
  // (also out of the tray) instead of opening a second window.
  if (self->window != nullptr) {
    gtk_widget_show(GTK_WIDGET(self->window));
    gtk_window_present(self->window);
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  gtk_window_set_default_size(window, 1280, 720);

  // If you want to use a header bar, uncomment the following lines.
  // Header bars are commonly used in GNOME based desktop environments and
  // allow additional widgets to be added to the title bar.
  // See https://docs.gtk.org/gtk3/class.HeaderBar.html
  // GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  // gtk_widget_show(GTK_WIDGET(header_bar));
  // gtk_header_bar_set_show_close_button(header_bar, TRUE);
  // gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  // Cleared by GTK when the window goes, so a late activate or open never presents a freed window.
  self->window = window;
  g_object_add_weak_pointer(G_OBJECT(window), reinterpret_cast<gpointer*>(&self->window));
  gtk_window_set_title(window, "gerdTV");
  g_signal_connect(window, "delete-event", G_CALLBACK(delete_event_cb), nullptr);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "gerdtv/platform", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, method_call_cb,
                                            self, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::open: gerdtv:// links, from this launch's arguments or another launch's (GApplication
// forwards them to the running instance over D-Bus). The window comes up or forward, then Dart gets the link.
// Debugging: `gerdtv 'gerdtv://play?channel=…'` with gerdTV running should switch the running one's channel.
static void my_application_open(GApplication* application, GFile** files, gint n_files, const gchar* hint) {
  MyApplication* self = MY_APPLICATION(application);
  my_application_activate(application);
  for (gint i = 0; i < n_files; i++) {
    g_autofree gchar* uri = g_file_get_uri(files[i]);
    if (!g_str_has_prefix(uri, "gerdtv://")) continue;
    if (self->dart_asked && self->channel != nullptr) {
      g_autoptr(FlValue) arg = fl_value_new_string(uri);
      fl_method_channel_invoke_method(self->channel, "link", arg, nullptr, nullptr, nullptr);
    } else {
      g_free(self->pending_link);
      self->pending_link = g_strdup(uri);
    }
  }
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name; gerdtv:// links are opened, not passed to Dart's main.
  g_autoptr(GPtrArray) dart_args = g_ptr_array_new();
  g_autoptr(GPtrArray) links = g_ptr_array_new_with_free_func(g_object_unref);
  for (gchar** a = *arguments + 1; *a != nullptr; a++) {
    if (g_str_has_prefix(*a, "gerdtv://")) {
      g_ptr_array_add(links, g_file_new_for_uri(*a));
    } else {
      g_ptr_array_add(dart_args, g_strdup(*a));
    }
  }
  g_ptr_array_add(dart_args, nullptr);
  self->dart_entrypoint_arguments = reinterpret_cast<gchar**>(g_ptr_array_steal(dart_args, nullptr));

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  // With gerdTV already running (is-remote), both calls go to that instance and this process ends.
  if (links->len > 0) {
    g_application_open(application, reinterpret_cast<GFile**>(links->pdata), links->len, "");
  } else {
    g_application_activate(application);
  }
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_pointer(&self->pending_link, g_free);
  g_clear_object(&self->channel);
  if (self->window != nullptr) {
    g_object_remove_weak_pointer(G_OBJECT(self->window), reinterpret_cast<gpointer*>(&self->window));
    self->window = nullptr;
  }
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->open = my_application_open;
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
                                     G_APPLICATION_HANDLES_OPEN, nullptr));
}
