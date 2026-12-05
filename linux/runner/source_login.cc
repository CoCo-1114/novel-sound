#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>
#include <libsoup/soup.h>
#include <webkit2/webkit2.h>

#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace {
struct Login {
  explicit Login(FlMethodCall* pending)
      : call(FL_METHOD_CALL(g_object_ref(pending))) {}
  ~Login() { g_object_unref(call); }
  FlMethodCall* call;
  GtkWidget* dialog = nullptr;
  WebKitWebView* browser = nullptr;
  std::string profile;
  std::string cookie_url;
  std::vector<std::string> hosts;
  std::vector<std::string> cookie_names;
  bool reading = false;
  bool finished = false;
};

std::shared_ptr<Login> active;
std::unordered_map<std::string,
                   std::unique_ptr<WebKitWebContext, decltype(&g_object_unref)>>
    profiles;

std::string text(FlValue* value) {
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
      ? fl_value_get_string(value) : "";
}

std::vector<std::string> list(FlValue* value) {
  if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_LIST
      || fl_value_get_length(value) > 16) return {};
  std::vector<std::string> result;
  for (size_t i = 0; i < fl_value_get_length(value); ++i) {
    auto entry = text(fl_value_get_list_value(value, i));
    if (entry.empty()) return {};
    result.push_back(entry);
  }
  return result;
}

bool allowed(const Login& login, const char* url) {
  if (!url) return false;
  g_autoptr(GUri) uri = g_uri_parse(url, G_URI_FLAGS_NONE, nullptr);
  if (!uri || g_strcmp0(g_uri_get_scheme(uri), "https") != 0 || g_uri_get_userinfo(uri)
      || (g_uri_get_port(uri) != -1 && g_uri_get_port(uri) != 443)) return false;
  const char* host = g_uri_get_host(uri);
  if (!host) return false;
  g_autofree gchar* lowercase = g_ascii_strdown(host, -1);
  for (const auto& scope : login.hosts) {
    if (scope == lowercase ||
        (scope.rfind("*.", 0) == 0 && g_str_has_suffix(lowercase, scope.c_str() + 1))) return true;
  }
  return false;
}

void reply(FlMethodCall* call, FlMethodResponse* response) {
  fl_method_call_respond(call, response, nullptr);
  g_object_unref(response);
}

void success(FlMethodCall* call, const char* session = nullptr) {
  g_autoptr(FlValue) value = session ? fl_value_new_string(session) : fl_value_new_null();
  reply(call, FL_METHOD_RESPONSE(fl_method_success_response_new(value)));
}

void finish(std::shared_ptr<Login> login, const char* session = nullptr) {
  if (login->finished) return;
  login->finished = true;
  if (active == login) active.reset();
  if (login->dialog) gtk_widget_destroy(login->dialog);
  success(login->call, session);
}

void read_finished(GObject* manager, GAsyncResult* result, gpointer data) {
  std::unique_ptr<std::shared_ptr<Login>> keep(static_cast<std::shared_ptr<Login>*>(data));
  const auto& login = *keep;
  GList* cookies = webkit_cookie_manager_get_cookies_finish(WEBKIT_COOKIE_MANAGER(manager), result, nullptr);
  std::string header;
  bool ready = false;
  for (GList* entry = cookies; entry; entry = entry->next) {
    auto* cookie = static_cast<SoupCookie*>(entry->data);
    const char* name = soup_cookie_get_name(cookie);
    const char* value = soup_cookie_get_value(cookie);
    if (!name || !value) continue;
    for (const auto& expected : login->cookie_names) {
      if (expected == name && *value) ready = true;
    }
    if (!header.empty()) header += "; ";
    header += std::string(name) + "=" + value;
    if (header.size() > 12 * 1024) break;
  }
  g_list_free_full(cookies, +[](gpointer cookie) { soup_cookie_free(static_cast<SoupCookie*>(cookie)); });
  if (login->finished) return;
  login->reading = false;
  if (!allowed(*login, webkit_web_view_get_uri(login->browser))) return;
  if (ready && header.size() <= 12 * 1024) {
    finish(login, header.c_str());
  } else {
    GtkWidget* alert = gtk_message_dialog_new(GTK_WINDOW(login->dialog), GTK_DIALOG_DESTROY_WITH_PARENT,
        GTK_MESSAGE_WARNING, GTK_BUTTONS_CLOSE, "%s", "请先在网页中完成登录。");
    g_signal_connect_swapped(alert, "response", G_CALLBACK(gtk_widget_destroy), alert);
    gtk_widget_show(alert);
  }
}

gboolean navigation(WebKitWebView*, WebKitPolicyDecision* decision,
                    WebKitPolicyDecisionType type, gpointer data) {
  if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) return FALSE;
  if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
    auto* policy = WEBKIT_NAVIGATION_POLICY_DECISION(decision);
    auto* action = webkit_navigation_policy_decision_get_navigation_action(policy);
    const char* url = webkit_uri_request_get_uri(webkit_navigation_action_get_request(action));
    if (allowed(*static_cast<Login*>(data), url)) return FALSE;
  }
  webkit_policy_decision_ignore(decision);
  return TRUE;
}

void response(GtkDialog*, gint code, gpointer data) {
  auto login = active;
  if (!login || login.get() != data) return;
  if (code != GTK_RESPONSE_ACCEPT) {
    finish(login);
  } else if (!login->reading &&
             allowed(*login, webkit_web_view_get_uri(login->browser))) {
    login->reading = true;
    auto* cookies = webkit_web_context_get_cookie_manager(webkit_web_view_get_context(login->browser));
    webkit_cookie_manager_get_cookies(cookies, login->cookie_url.c_str(), nullptr,
                                      read_finished, new std::shared_ptr<Login>(login));
  }
}

void handle(FlMethodChannel*, FlMethodCall* call, gpointer parent) {
  const std::string method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  const auto read = [args](const char* key) -> FlValue* {
    return args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(args, key) : nullptr;
  };
  const auto fail = [call](const char* code, const char* message) {
    reply(call, FL_METHOD_RESPONSE(fl_method_error_response_new(code, message, nullptr)));
  };
  const std::string profile = text(read("profile"));
  if (!g_regex_match_simple("^source_[a-f0-9]{48}$", profile.c_str(),
                           GRegexCompileFlags(0), GRegexMatchFlags(0))) {
    fail("INVALID_LOGIN", "登录配置无效");
    return;
  }
  if (method == "cancelLogin") {
    if (active && active->profile == profile) finish(active);
    success(call);
    return;
  }
  if (method != "login" && method != "clearSession") {
    reply(call, FL_METHOD_RESPONSE(fl_method_not_implemented_response_new()));
    return;
  }
  if (active && (method == "login" || active->profile == profile)) {
    fail("LOGIN_BUSY", "登录窗口正在处理");
    return;
  }
  if (method == "clearSession") {
    profiles.erase(profile);
    success(call);
    return;
  }
  auto login = std::make_shared<Login>(call);
  login->profile = profile;
  login->hosts = list(read("navigationHosts"));
  login->cookie_names = list(read("sessionCookies"));
  login->cookie_url = text(read("cookieUrl"));
  const auto entry = text(read("entryUrl"));
  const auto title = text(read("title"));
  if (title.empty() || login->cookie_names.empty() || !allowed(*login, entry.c_str()) ||
      !allowed(*login, login->cookie_url.c_str())) {
    fail("INVALID_LOGIN", "登录配置无效");
    return;
  }
  login->dialog = gtk_dialog_new_with_buttons(title.c_str(), GTK_WINDOW(parent),
      GtkDialogFlags(GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT),
      "取消", GTK_RESPONSE_CANCEL, "完成登录", GTK_RESPONSE_ACCEPT, nullptr);
  gtk_window_set_default_size(GTK_WINDOW(login->dialog), 800, 640);
  auto context = profiles.find(profile);
  if (context == profiles.end()) {
    context = profiles.try_emplace(profile, webkit_web_context_new_ephemeral(),
                                   g_object_unref).first;
  }
  GtkWidget* browser = webkit_web_view_new_with_context(context->second.get());
  login->browser = WEBKIT_WEB_VIEW(browser);
  gtk_box_pack_start(GTK_BOX(gtk_dialog_get_content_area(GTK_DIALOG(login->dialog))),
                     browser, TRUE, TRUE, 0);
  g_signal_connect(browser, "decide-policy", G_CALLBACK(navigation), login.get());
  g_signal_connect(login->dialog, "response", G_CALLBACK(response), login.get());
  g_signal_connect(login->dialog, "destroy", G_CALLBACK(+[](GtkWidget*, gpointer data) {
    if (active && active.get() == data) {
      active->dialog = nullptr;
      finish(active);
    }
  }), login.get());
  active = login;
  gtk_widget_show_all(login->dialog);
  webkit_web_view_load_uri(login->browser, entry.c_str());
}
}  // namespace

void register_source_login(FlBinaryMessenger* messenger, GtkWindow* parent) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  auto* channel = fl_method_channel_new(messenger, "fqapp/source_login", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, handle, parent, nullptr);
  g_object_set_data_full(G_OBJECT(parent), "source-login-channel", channel, +[](gpointer data) {
    auto* channel = FL_METHOD_CHANNEL(data);
    fl_method_channel_set_method_call_handler(channel, nullptr, nullptr, nullptr);
    g_object_unref(channel);
  });
}
