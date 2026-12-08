#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <glib/gstdio.h>
#include <sys/stat.h>
#include <unistd.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  FlMethodChannel* desktop_channel;
  GtkWindow* window;
  gboolean closing;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static void desktop_method_call(FlMethodChannel* channel, FlMethodCall* call,
                                gpointer user_data) {
  (void)channel;
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* arguments = fl_method_call_get_args(call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "activate") == 0) {
    if (self->window) gtk_window_present(self->window);
    response = self->window && gtk_widget_get_visible(GTK_WIDGET(self->window))
        ? FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr))
        : FL_METHOD_RESPONSE(fl_method_error_response_new(
              "window_unavailable", "The player window could not be shown.", nullptr));
  } else if (g_strcmp0(method, "hide") == 0) {
    if (self->window) gtk_widget_hide(GTK_WIDGET(self->window));
    response = self->window && !gtk_widget_get_visible(GTK_WIDGET(self->window))
        ? FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr))
        : FL_METHOD_RESPONSE(fl_method_error_response_new(
              "window_unavailable", "The player window could not be hidden.", nullptr));
  } else if (g_strcmp0(method, "requestClose") == 0) {
    if (self->window) {
      // Complete this method reply before a close can tear down the messenger.
      g_idle_add_full(G_PRIORITY_DEFAULT_IDLE,
          [](gpointer data) -> gboolean {
            MyApplication* application = MY_APPLICATION(data);
            if (application->window) gtk_window_close(application->window);
            return G_SOURCE_REMOVE;
          }, g_object_ref(self), g_object_unref);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    } else {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "window_unavailable", "The player window is unavailable.", nullptr));
    }
  } else if (g_strcmp0(method, "allowForeground") == 0) {
    // Window activation is mediated by the desktop compositor on Linux.
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (g_strcmp0(method, "prepareInstanceDirectory") == 0) {
    const gchar* path = arguments && fl_value_get_type(arguments) == FL_VALUE_TYPE_STRING
        ? fl_value_get_string(arguments) : nullptr;
    GStatBuf status;
    if (path && g_lstat(path, &status) == 0 && S_ISDIR(status.st_mode) &&
        status.st_uid == geteuid() && g_chmod(path, 0700) == 0) {
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    } else {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "private_directory_failed", "Cannot secure the instance directory.",
          nullptr));
    }
  } else if (g_strcmp0(method, "showStartupError") == 0) {
    const gchar* message = arguments && fl_value_get_type(arguments) == FL_VALUE_TYPE_STRING
        ? fl_value_get_string(arguments) : "无法启动听泊。";
    GtkWidget* dialog = gtk_message_dialog_new(
        self->window, GTK_DIALOG_MODAL, GTK_MESSAGE_WARNING, GTK_BUTTONS_OK,
        "%s", message);
    gtk_window_set_title(GTK_WINDOW(dialog), "听泊 · Tuneberth");
    gtk_dialog_run(GTK_DIALOG(dialog));
    gtk_widget_destroy(dialog);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

static void desktop_close_finished(GObject* object, GAsyncResult* result,
                                    gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(FlMethodResponse) response = fl_method_channel_invoke_method_finish(
      FL_METHOD_CHANNEL(object), result, &error);
  if (error || !response || !FL_IS_METHOD_SUCCESS_RESPONSE(response)) {
    // Keep the window and process resources alive when Dart cannot confirm
    // that its runtime graph has drained. The user can request exit again.
    self->closing = FALSE;
    g_object_unref(self);
    return;
  }
  FlValue* value = fl_method_success_response_get_result(
      FL_METHOD_SUCCESS_RESPONSE(response));
  const gchar* action = value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
      ? fl_value_get_string(value) : nullptr;
  if (g_strcmp0(action, "exit") != 0) {
    // A hide decision has already confirmed window hiding in Dart. Keep the
    // same view and audio owners; malformed replies also never grant exit.
    self->closing = FALSE;
    g_object_unref(self);
    return;
  }
  // Return from the Flutter method-reply callback before quitting. Match the
  // engine's application exit path: directly destroying the implicit FlView
  // can race its renderer shutdown. Dart has already released the player and
  // process owners, so the native application can now complete its own exit.
  g_idle_add_full(
      G_PRIORITY_DEFAULT_IDLE,
      [](gpointer data) -> gboolean {
        MyApplication* application = MY_APPLICATION(data);
        g_autoptr(GList) windows = g_list_copy(
            gtk_application_get_windows(GTK_APPLICATION(application)));
        for (GList* link = windows; link != nullptr; link = link->next) {
          // GtkApplication windows hold a reference back to the application.
          // Break that cycle, as FlPlatformHandler does, without tearing down
          // the implicit view inside Flutter's method-reply callback.
          gtk_window_set_application(GTK_WINDOW(link->data), nullptr);
        }
        g_application_quit(G_APPLICATION(application));
        return G_SOURCE_REMOVE;
      },
      self, g_object_unref);
}

static gboolean desktop_delete_event(GtkWidget* widget, GdkEvent* event,
                                      gpointer user_data) {
  (void)widget;
  (void)event;
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->closing) return TRUE;
  self->closing = TRUE;
  fl_method_channel_invoke_method(self->desktop_channel, "requestClose", nullptr,
                                  nullptr, desktop_close_finished,
                                  g_object_ref(self));
  return TRUE;
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;
  g_object_add_weak_pointer(G_OBJECT(window),
                           reinterpret_cast<gpointer*>(&self->window));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "听泊 · Tuneberth");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "听泊 · Tuneberth");
  }

  gtk_window_set_default_size(window, 1280, 720);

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
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->desktop_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "tuneberth/desktop_window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->desktop_channel,
                                             desktop_method_call, self, nullptr);
  // FlView installs its own delete-event handler during realization. That
  // handler stops propagation and requests the engine's default application
  // exit, which would bypass the Dart runtime drain and instance lock owner.
  // Register this handler first, with its channel already ready, so only a
  // successful runtime-close acknowledgement can destroy the player window.
  g_signal_connect(window, "delete-event", G_CALLBACK(desktop_delete_event), self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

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
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->desktop_channel);
  if (self->window) {
    g_object_remove_weak_pointer(G_OBJECT(self->window),
                                reinterpret_cast<gpointer*>(&self->window));
    self->window = nullptr;
  }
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
