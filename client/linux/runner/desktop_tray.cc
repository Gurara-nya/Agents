#include "desktop_tray.h"

#include <gmodule.h>

#include <memory>

struct _AppIndicator;

namespace {

constexpr char kWatcher[] = "org.kde.StatusNotifierWatcher";
constexpr char kWatcherPath[] = "/StatusNotifierWatcher";
constexpr char kHostRegistered[] = "IsStatusNotifierHostRegistered";
constexpr char kTrayDataKey[] = "agents-desktop-tray";

void show_host_settings_error(GtkWindow* window) {
  gtk_window_present(window);
  GtkWidget* dialog = gtk_message_dialog_new(
      window, GTK_DIALOG_DESTROY_WITH_PARENT, GTK_MESSAGE_ERROR,
      GTK_BUTTONS_CLOSE, "%s",
      "无法打开本机主机设置。请确认 AgentsHost 已启动。");
  g_signal_connect(dialog, "response", G_CALLBACK(gtk_widget_destroy), nullptr);
  gtk_widget_show(dialog);
}

void on_host_settings_ready(GObject* source, GAsyncResult* result,
                            gpointer user_data) {
  std::unique_ptr<GWeakRef> window_ref(static_cast<GWeakRef*>(user_data));
  g_autoptr(GtkWindow) window = GTK_WINDOW(g_weak_ref_get(window_ref.get()));
  g_weak_ref_clear(window_ref.get());

  GSubprocess* process = G_SUBPROCESS(source);
  g_autofree gchar* output = nullptr;
  const gboolean read = g_subprocess_communicate_utf8_finish(
      process, result, &output, nullptr, nullptr);
  if (window == nullptr) return;

  // The CLI validates the running host and returns a URL with a private key.
  // Keep it in memory and open only the local settings page.
  g_autoptr(GUri) uri = nullptr;
  if (read && g_subprocess_get_successful(process) && output != nullptr) {
    g_strstrip(output);
    uri = g_uri_parse(output, G_URI_FLAGS_NONE, nullptr);
  }
  if (uri == nullptr || g_strcmp0(g_uri_get_scheme(uri), "http") != 0 ||
      g_strcmp0(g_uri_get_host(uri), "127.0.0.1") != 0 ||
      g_uri_get_port(uri) <= 0 || g_uri_get_userinfo(uri) != nullptr ||
      g_strcmp0(g_uri_get_path(uri), "/host-settings") != 0 ||
      g_uri_get_query(uri) != nullptr || g_uri_get_fragment(uri) == nullptr ||
      !g_str_has_prefix(g_uri_get_fragment(uri), "key=") ||
      !gtk_show_uri_on_window(window, output, GDK_CURRENT_TIME, nullptr)) {
    show_host_settings_error(window);
  }
}

}  // namespace

DesktopTray::DesktopTray(GtkWindow* window, const char* icon)
    : window_(window) {
  g_object_add_weak_pointer(G_OBJECT(window_),
                           reinterpret_cast<gpointer*>(&window_));

  // The portable build also runs on desktops without Ayatana installed.
  GModule* library =
      g_module_open("libayatana-appindicator3.so.1", G_MODULE_BIND_LOCAL);
  if (library == nullptr) return;

  gpointer get_type = nullptr;
  gpointer set_menu = nullptr;
  if (!g_module_symbol(library, "app_indicator_get_type", &get_type) ||
      !g_module_symbol(library, "app_indicator_set_menu", &set_menu)) {
    g_module_close(library);
    return;
  }
  // AppIndicator registers a GType whose callbacks must stay loaded.
  g_module_make_resident(library);
  g_module_close(library);

  using GetType = GType (*)();
  using SetMenu = void (*)(_AppIndicator*, GtkMenu*);
  indicator_ = G_OBJECT(g_object_new(
      reinterpret_cast<GetType>(get_type)(), "id", "agents-client", "category",
      "ApplicationStatus", "icon-name", icon, nullptr));
  if (indicator_ == nullptr) return;

  g_signal_connect(
      indicator_, "connection-changed",
      G_CALLBACK(+[](GObject*, gboolean registered, DesktopTray* tray) {
        tray->registered_ = registered;
        tray->RestoreIfUnavailable();
      }),
      this);

  menu_ = GTK_WIDGET(g_object_ref_sink(gtk_menu_new()));
  GtkWidget* open = gtk_menu_item_new_with_label("打开 Agents");
  g_signal_connect_object(open, "activate", G_CALLBACK(gtk_window_present),
                          window_, G_CONNECT_SWAPPED);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu_), open);

  host_executable_ = g_find_program_in_path("agents-host");
  if (host_executable_ == nullptr) {
    g_autofree gchar* path = g_build_filename(
        g_get_home_dir(), ".local", "bin", "agents-host", nullptr);
    if (g_file_test(path, G_FILE_TEST_IS_EXECUTABLE)) {
      host_executable_ = g_steal_pointer(&path);
    }
  }
  if (host_executable_ != nullptr) {
    GtkWidget* settings = gtk_menu_item_new_with_label("本机主机设置…");
    g_signal_connect(
        settings, "activate",
        G_CALLBACK(+[](GtkMenuItem*, DesktopTray* tray) {
          tray->OpenHostSettings();
        }),
        this);
    gtk_menu_shell_append(GTK_MENU_SHELL(menu_), settings);
  }

  GtkWidget* quit = gtk_menu_item_new_with_label("退出 Agents");
  g_signal_connect(
      quit, "activate",
      G_CALLBACK(+[](GtkMenuItem*, DesktopTray* tray) { tray->Quit(); }),
      this);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu_), quit);
  gtk_widget_show_all(menu_);
  reinterpret_cast<SetMenu>(set_menu)(
      reinterpret_cast<_AppIndicator*>(indicator_), GTK_MENU(menu_));
  g_object_set(indicator_, "title", "Agents", "status", "Active", nullptr);
  WatchTrayHost();
}

DesktopTray::~DesktopTray() {
  if (indicator_ != nullptr) {
    g_object_set_data(indicator_, kTrayDataKey, nullptr);
    g_signal_handlers_disconnect_by_data(indicator_, this);
  }
  if (watcher_ != nullptr) g_signal_handlers_disconnect_by_data(watcher_, this);
  g_clear_object(&watcher_);
  g_clear_object(&indicator_);
  if (menu_ != nullptr) gtk_widget_destroy(menu_);
  g_clear_object(&menu_);
  g_clear_weak_pointer(&window_);
  g_free(host_executable_);
}

void DesktopTray::WatchTrayHost() {
  g_object_set_data(indicator_, kTrayDataKey, this);
  auto* indicator_ref = new GWeakRef;
  g_weak_ref_init(indicator_ref, indicator_);

  // The watcher is provided by the desktop. Keep startup responsive while it
  // answers GetAll and enable hiding once both registration checks pass.
  g_dbus_proxy_new_for_bus(
      G_BUS_TYPE_SESSION, G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START, nullptr,
      kWatcher, kWatcherPath, kWatcher, nullptr,
      +[](GObject*, GAsyncResult* result, gpointer data) {
        std::unique_ptr<GWeakRef> ref(static_cast<GWeakRef*>(data));
        g_autoptr(GObject) indicator = G_OBJECT(g_weak_ref_get(ref.get()));
        g_weak_ref_clear(ref.get());
        g_autoptr(GDBusProxy) watcher =
            g_dbus_proxy_new_for_bus_finish(result, nullptr);
        if (indicator == nullptr || watcher == nullptr) return;

        auto* tray = static_cast<DesktopTray*>(
            g_object_get_data(indicator, kTrayDataKey));
        if (tray == nullptr) return;
        tray->watcher_ = g_steal_pointer(&watcher);
        tray->ConnectWatcher();
      },
      indicator_ref);
}

void DesktopTray::ConnectWatcher() {
  g_signal_connect(
      watcher_, "notify::g-name-owner",
      G_CALLBACK(+[](GObject*, GParamSpec*, DesktopTray* tray) {
        tray->RestoreIfUnavailable();
      }),
      this);
  g_signal_connect(
      watcher_, "g-properties-changed",
      G_CALLBACK(+[](GDBusProxy*, GVariant*, const char* const*,
                     DesktopTray* tray) { tray->RestoreIfUnavailable(); }),
      this);
  g_signal_connect(
      watcher_, "g-signal",
      G_CALLBACK(+[](GDBusProxy* proxy, const char*, const char* signal,
                     GVariant*, DesktopTray* tray) {
        const bool registered =
            g_str_equal(signal, "StatusNotifierHostRegistered");
        if (!registered &&
            !g_str_equal(signal, "StatusNotifierHostUnregistered")) {
          return;
        }
        g_dbus_proxy_set_cached_property(proxy, kHostRegistered,
                                        g_variant_new_boolean(registered));
        tray->RestoreIfUnavailable();
      }),
      this);
}

void DesktopTray::Configure(bool close_to_tray, const char* title) {
  close_to_tray_ = close_to_tray;
  if (indicator_ != nullptr && title != nullptr) {
    g_object_set(indicator_, "title", title, nullptr);
  }
}

bool DesktopTray::Available() const {
  if (!registered_ || watcher_ == nullptr) return false;
  g_autoptr(GVariant) registered =
      g_dbus_proxy_get_cached_property(watcher_, kHostRegistered);
  return registered != nullptr &&
         g_variant_is_of_type(registered, G_VARIANT_TYPE_BOOLEAN) &&
         g_variant_get_boolean(registered);
}

bool DesktopTray::HideOnClose() {
  return close_to_tray_ && Hide();
}

bool DesktopTray::Hide() {
  if (window_ == nullptr || !Available()) return false;
  hidden_ = true;
  gtk_widget_hide(GTK_WIDGET(window_));
  return true;
}

void DesktopTray::Quit() {
  if (window_ == nullptr) return;
  // Use Flutter's normal exit request so it can finish saving preferences.
  close_to_tray_ = false;
  gtk_window_close(window_);
}

void DesktopTray::RestoreIfUnavailable() {
  if (!hidden_ || window_ == nullptr || Available()) return;
  hidden_ = false;
  if (!gtk_widget_get_visible(GTK_WIDGET(window_))) {
    gtk_window_present(window_);
  }
}

void DesktopTray::OpenHostSettings() {
  if (window_ == nullptr) return;
  g_autoptr(GSubprocess) process = g_subprocess_new(
      static_cast<GSubprocessFlags>(G_SUBPROCESS_FLAGS_STDOUT_PIPE |
                                    G_SUBPROCESS_FLAGS_STDERR_SILENCE),
      nullptr, host_executable_, "settings", nullptr);
  if (process == nullptr) {
    show_host_settings_error(window_);
    return;
  }
  auto* window_ref = new GWeakRef;
  g_weak_ref_init(window_ref, G_OBJECT(window_));
  g_subprocess_communicate_utf8_async(process, nullptr, nullptr,
                                      on_host_settings_ready, window_ref);
}
