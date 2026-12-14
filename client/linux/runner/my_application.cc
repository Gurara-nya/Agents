#include "my_application.h"

#include <cstring>
#include <flutter_linux/flutter_linux.h>

#include "desktop_notifications.h"
#include "desktop_tray.h"
#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlMethodChannel* window_channel;
  DesktopTray* tray;
  DesktopNotifications* notifications;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Sync GTK window chrome with the active Flutter theme.
static void apply_gtk_dark_theme(gboolean dark) {
  GtkSettings* settings = gtk_settings_get_default();
  if (settings != nullptr) {
    g_object_set(settings, "gtk-application-prefer-dark-theme", dark, nullptr);
  }
}

static void window_method_call_cb(FlMethodChannel* channel,
                                  FlMethodCall* method_call,
                                  gpointer user_data) {
  (void)channel;
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);
  if (args != nullptr && fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    args = nullptr;
  }
  const auto lookup = [args](const char* key, FlValueType type) -> FlValue* {
    FlValue* value = args == nullptr ? nullptr : fl_value_lookup_string(args, key);
    return value != nullptr && fl_value_get_type(value) == type ? value : nullptr;
  };
  const bool quit = std::strcmp(method, "quitApp") == 0;
  g_autoptr(FlMethodResponse) response = nullptr;

  if (std::strcmp(method, "setCaption") == 0) {
    if (FlValue* dark = lookup("dark", FL_VALUE_TYPE_BOOL)) {
      apply_gtk_dark_theme(fl_value_get_bool(dark));
    }
  } else if (std::strcmp(method, "setTrayConfig") == 0) {
    if (FlValue* close = lookup("closeToTray", FL_VALUE_TYPE_BOOL)) {
      FlValue* tooltip = lookup("tooltip", FL_VALUE_TYPE_STRING);
      self->tray->Configure(fl_value_get_bool(close),
                            tooltip == nullptr ? nullptr
                                               : fl_value_get_string(tooltip));
    }
  } else if (std::strcmp(method, "hideToTray") == 0) {
    if (!self->tray->Hide()) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "tray-unavailable", "No system tray is available.", nullptr));
    }
  } else if (std::strcmp(method, "showNotification") == 0) {
    self->notifications->Show(args);
  } else if (std::strcmp(method, "cancelNotification") == 0) {
    if (FlValue* tag = lookup("tag", FL_VALUE_TYPE_STRING)) {
      self->notifications->Cancel(fl_value_get_string(tag));
    }
  } else if (std::strcmp(method, "cancelAllNotifications") == 0) {
    self->notifications->CancelAll();
  } else if (std::strcmp(method, "notificationsAllowed") == 0) {
    g_autoptr(FlValue) allowed =
        fl_value_new_bool(self->notifications->Available());
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(allowed));
  } else if (!quit) {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  if (response == nullptr) {
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  }
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond to window method call: %s", error->message);
  }
  if (quit) self->tray->Quit();
}

static gboolean window_delete_cb(GtkWidget*, GdkEvent*, MyApplication* self) {
  return self->tray != nullptr && self->tray->HideOnClose();
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  (void)self;
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* existing = gtk_application_get_active_window(GTK_APPLICATION(self));
  if (existing != nullptr) {
    gtk_window_present(existing);
    return;
  }

  apply_gtk_dark_theme(TRUE);

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  // FlView installs Flutter's exit handler on realize. Handle tray closes first.
  g_signal_connect(window, "delete-event", G_CALLBACK(window_delete_cb), self);
  gtk_window_set_default_size(window, 1440, 900);
  gtk_window_set_title(window, "Agents");
  gtk_window_set_icon_name(window, "dev.agents.agents_client");
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  g_autofree gchar* icon = nullptr;
  if (executable != nullptr) {
    g_autofree gchar* directory = g_path_get_dirname(executable);
    icon = g_build_filename(directory, "data", "agents.png", nullptr);
    if (g_file_test(icon, G_FILE_TEST_IS_REGULAR)) {
      gtk_window_set_icon_from_file(window, icon, nullptr);
    } else {
      g_clear_pointer(&icon, g_free);
    }
  }

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, "#07090E");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  FlEngine* engine = fl_view_get_engine(view);
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(engine);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_clear_object(&self->window_channel);
  self->window_channel = fl_method_channel_new(messenger, "agents/window",
                                               FL_METHOD_CODEC(codec));
  const char* desktop_icon = icon != nullptr ? icon : APPLICATION_ID;
  self->tray = new DesktopTray(window, desktop_icon);
  self->notifications =
      new DesktopNotifications(window, self->window_channel, desktop_icon);
  fl_method_channel_set_method_call_handler(
      self->window_channel, window_method_call_cb, self, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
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
  MyApplication* self = MY_APPLICATION(application);
  if (self->window_channel != nullptr) {
    fl_method_channel_set_method_call_handler(self->window_channel, nullptr,
                                             nullptr, nullptr);
  }
  delete self->notifications;
  self->notifications = nullptr;
  delete self->tray;
  self->tray = nullptr;

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_object(&self->window_channel);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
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
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
