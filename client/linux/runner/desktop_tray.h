#ifndef AGENTS_DESKTOP_TRAY_H_
#define AGENTS_DESKTOP_TRAY_H_

#include <gtk/gtk.h>

class DesktopTray {
 public:
  DesktopTray(GtkWindow* window, const char* icon);
  ~DesktopTray();

  void Configure(bool close_to_tray, const char* title);
  bool HideOnClose();
  bool Hide();
  void Quit();

 private:
  void WatchTrayHost();
  void ConnectWatcher();
  bool Available() const;
  void RestoreIfUnavailable();
  void OpenHostSettings();

  GtkWindow* window_;
  GObject* indicator_ = nullptr;
  GDBusProxy* watcher_ = nullptr;
  GtkWidget* menu_ = nullptr;
  gchar* host_executable_ = nullptr;
  bool registered_ = false;
  bool close_to_tray_ = false;
  bool hidden_ = false;
};

#endif  // AGENTS_DESKTOP_TRAY_H_
