#ifndef AGENTS_DESKTOP_NOTIFICATIONS_H_
#define AGENTS_DESKTOP_NOTIFICATIONS_H_

#include <flutter_linux/flutter_linux.h>

#include <memory>
#include <string>
#include <unordered_map>

class DesktopNotifications {
 public:
  DesktopNotifications(GtkWindow* window, FlMethodChannel* channel,
                       const char* icon);
  ~DesktopNotifications();

  bool Available() const;
  void Show(FlValue* args);
  void Cancel(const char* tag);
  void CancelAll();

 private:
  struct Notice;
  struct ShowRequest;
  using Notices = std::unordered_map<std::string, std::shared_ptr<Notice>>;

  static void OnShown(GObject* source, GAsyncResult* result, gpointer data);
  static void Close(GDBusConnection* bus, const Notice& notice);
  void OnSignal(const char* sender, const char* signal, GVariant* parameters);

  GtkWindow* window_;
  FlMethodChannel* channel_;
  std::string icon_;
  GDBusProxy* proxy_ = nullptr;
  std::shared_ptr<Notices> notices_ = std::make_shared<Notices>();
};

#endif  // AGENTS_DESKTOP_NOTIFICATIONS_H_
