#include "desktop_notifications.h"

#include <algorithm>
#include <cstring>

namespace {

constexpr char kNotificationService[] = "org.freedesktop.Notifications";
constexpr char kNotificationPath[] = "/org/freedesktop/Notifications";
constexpr int kTimeoutMs = 3000;

const char* string_arg(FlValue* args, const char* key) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return "";
  }
  FlValue* value = fl_value_lookup_string(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : "";
}

}  // namespace

struct DesktopNotifications::Notice {
  std::string owner;
  std::string tag;
  std::string room_id;
  std::string kind;
  std::string target_id;
  guint32 id = 0;
};

struct DesktopNotifications::ShowRequest {
  std::weak_ptr<Notices> notices;
  std::shared_ptr<Notice> notice;
};

DesktopNotifications::DesktopNotifications(GtkWindow* window,
                                            FlMethodChannel* channel,
                                            const char* icon)
    : window_(window), channel_(channel), icon_(icon) {
  g_object_add_weak_pointer(G_OBJECT(window_),
                           reinterpret_cast<gpointer*>(&window_));
  proxy_ = g_dbus_proxy_new_for_bus_sync(
      G_BUS_TYPE_SESSION,
      static_cast<GDBusProxyFlags>(G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START |
                                   G_DBUS_PROXY_FLAGS_DO_NOT_LOAD_PROPERTIES),
      nullptr, kNotificationService, kNotificationPath, kNotificationService,
      nullptr, nullptr);
  if (proxy_ == nullptr) return;

  g_signal_connect(
      proxy_, "g-signal",
      G_CALLBACK(+[](GDBusProxy*, const char* sender, const char* signal,
                     GVariant* parameters, DesktopNotifications* self) {
        self->OnSignal(sender, signal, parameters);
      }),
      this);
  g_signal_connect(
      proxy_, "notify::g-name-owner",
      G_CALLBACK(+[](GDBusProxy* proxy, GParamSpec*, DesktopNotifications* self) {
        g_autofree gchar* owner = g_dbus_proxy_get_name_owner(proxy);
        auto& notices = *self->notices_;
        for (auto entry = notices.begin(); entry != notices.end();) {
          const std::string& sender = entry->second->owner;
          // A pending Notify may be what started the new service.
          if (!sender.empty() && g_strcmp0(sender.c_str(), owner) != 0) {
            entry = notices.erase(entry);
          } else {
            ++entry;
          }
        }
      }),
      this);
}

DesktopNotifications::~DesktopNotifications() {
  CancelAll();
  if (proxy_ != nullptr) g_signal_handlers_disconnect_by_data(proxy_, this);
  g_clear_object(&proxy_);
  g_clear_weak_pointer(&window_);
}

bool DesktopNotifications::Available() const {
  g_autofree gchar* owner =
      proxy_ == nullptr ? nullptr : g_dbus_proxy_get_name_owner(proxy_);
  return owner != nullptr;
}

void DesktopNotifications::Show(FlValue* args) {
  const char* tag = string_arg(args, "tag");
  if (*tag == '\0' || proxy_ == nullptr) return;

  Cancel(tag);
  auto notice = std::make_shared<Notice>();
  notice->tag = tag;
  notice->room_id = string_arg(args, "roomId");
  notice->kind = string_arg(args, "kind");
  notice->target_id = string_arg(args, "targetId");
  (*notices_)[tag] = notice;

  const char* actions[] = {"default", "打开 Agents", nullptr};
  GVariantBuilder hints;
  g_variant_builder_init(&hints, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&hints, "{sv}", "desktop-entry",
                        g_variant_new_string(APPLICATION_ID));
  g_autofree gchar* body = g_markup_escape_text(string_arg(args, "body"), -1);
  // Use the well-known name for activation and keep the reply's unique sender.
  g_autoptr(GDBusMessage) message = g_dbus_message_new_method_call(
      kNotificationService, kNotificationPath, kNotificationService, "Notify");
  g_dbus_message_set_body(
      message,
      g_variant_new("(susss^asa{sv}i)", "Agents", 0u, icon_.c_str(),
                    string_arg(args, "title"), body, actions, &hints, -1));
  // Keep the reply even if the daemon is busy. Cancel may need its ID.
  g_dbus_connection_send_message_with_reply(
      g_dbus_proxy_get_connection(proxy_), message,
      G_DBUS_SEND_MESSAGE_FLAGS_NONE, G_MAXINT, nullptr, nullptr, OnShown,
      new ShowRequest{notices_, notice});
}

void DesktopNotifications::OnShown(GObject* source, GAsyncResult* result,
                                    gpointer data) {
  std::unique_ptr<ShowRequest> request(static_cast<ShowRequest*>(data));
  GDBusConnection* bus = G_DBUS_CONNECTION(source);
  g_autoptr(GDBusMessage) reply =
      g_dbus_connection_send_message_with_reply_finish(bus, result, nullptr);
  Notice& notice = *request->notice;
  if (reply != nullptr && g_dbus_message_get_message_type(reply) ==
                              G_DBUS_MESSAGE_TYPE_METHOD_RETURN) {
    const gchar* sender = g_dbus_message_get_sender(reply);
    GVariant* body = g_dbus_message_get_body(reply);
    if (sender != nullptr && g_dbus_is_unique_name(sender) && body != nullptr &&
        g_variant_is_of_type(body, G_VARIANT_TYPE("(u)"))) {
      notice.owner = sender;
      g_variant_get(body, "(u)", &notice.id);
    }
  }

  if (auto notices = request->notices.lock()) {
    const auto current = notices->find(notice.tag);
    if (current != notices->end() && current->second == request->notice) {
      if (notice.id == 0) notices->erase(current);
      return;
    }
  }
  // A cancel or a replacement can arrive while Notify is still in flight.
  Close(bus, notice);
}

void DesktopNotifications::Close(GDBusConnection* bus, const Notice& notice) {
  if (notice.id == 0) return;
  g_dbus_connection_call(bus, notice.owner.c_str(), kNotificationPath,
                         kNotificationService, "CloseNotification",
                         g_variant_new("(u)", notice.id), nullptr,
                         G_DBUS_CALL_FLAGS_NONE, kTimeoutMs, nullptr, nullptr,
                         nullptr);
}

void DesktopNotifications::Cancel(const char* tag) {
  if (tag == nullptr) return;
  const auto current = notices_->find(tag);
  if (current == notices_->end()) return;
  Close(g_dbus_proxy_get_connection(proxy_), *current->second);
  notices_->erase(current);
}

void DesktopNotifications::CancelAll() {
  if (proxy_ == nullptr) return;
  GDBusConnection* bus = g_dbus_proxy_get_connection(proxy_);
  for (const auto& entry : *notices_) Close(bus, *entry.second);
  notices_->clear();
}

void DesktopNotifications::OnSignal(const char* sender, const char* signal,
                                    GVariant* parameters) {
  const bool action =
      std::strcmp(signal, "ActionInvoked") == 0 &&
      g_variant_is_of_type(parameters, G_VARIANT_TYPE("(us)"));
  const bool closed =
      std::strcmp(signal, "NotificationClosed") == 0 &&
      g_variant_is_of_type(parameters, G_VARIANT_TYPE("(uu)"));
  if (!action && !closed) return;

  guint32 id = 0;
  g_variant_get_child(parameters, 0, "u", &id);
  if (id == 0 || sender == nullptr) return;
  const auto current = std::find_if(
      notices_->begin(), notices_->end(),
      [id, sender](const Notices::value_type& entry) {
        return entry.second->id == id && entry.second->owner == sender;
      });
  if (current == notices_->end()) return;
  if (closed) {
    notices_->erase(current);
    return;
  }

  const char* option = nullptr;
  g_variant_get_child(parameters, 1, "&s", &option);
  if (window_ == nullptr || std::strcmp(option, "default") != 0) return;
  const Notice& notice = *current->second;
  g_autoptr(FlValue) event = fl_value_new_map();
  fl_value_set_string_take(event, "tag",
                           fl_value_new_string(notice.tag.c_str()));
  fl_value_set_string_take(event, "roomId",
                           fl_value_new_string(notice.room_id.c_str()));
  fl_value_set_string_take(event, "kind",
                           fl_value_new_string(notice.kind.c_str()));
  fl_value_set_string_take(event, "targetId",
                           fl_value_new_string(notice.target_id.c_str()));
  gtk_window_present(window_);
  fl_method_channel_invoke_method(channel_, "notificationTap", event, nullptr,
                                  nullptr, nullptr);
}
