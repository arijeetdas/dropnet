#include "my_application.h"

#include <dlfcn.h>
#include <flutter_linux/flutter_linux.h>
#include <string.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

namespace {
constexpr const char kShareIntentChannel[] = "dropnet/share_intent";
constexpr const char kConsumePendingFilesMethod[] = "consumePendingSharedFiles";
constexpr const char kConsumePendingPayloadMethod[] = "consumePendingSharedPayload";
}

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GPtrArray* pending_shared_file_paths;
  GPtrArray* pending_shared_texts;
  FlMethodChannel* share_channel;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

static FlMethodResponse* consume_pending_shared_files(MyApplication* self) {
  g_autoptr(FlValue) list = fl_value_new_list();
  for (guint index = 0; index < self->pending_shared_file_paths->len; index++) {
    const char* path = static_cast<const char*>(g_ptr_array_index(self->pending_shared_file_paths, index));
    fl_value_append_take(list, fl_value_new_string(path));
  }
  g_ptr_array_set_size(self->pending_shared_file_paths, 0);
  return FL_METHOD_RESPONSE(fl_method_success_response_new(list));
}

static FlMethodResponse* consume_pending_shared_payload(MyApplication* self) {
  g_autoptr(FlValue) files = fl_value_new_list();
  for (guint index = 0; index < self->pending_shared_file_paths->len; index++) {
    const char* path = static_cast<const char*>(g_ptr_array_index(self->pending_shared_file_paths, index));
    fl_value_append_take(files, fl_value_new_string(path));
  }

  g_autoptr(FlValue) texts = fl_value_new_list();
  for (guint index = 0; index < self->pending_shared_texts->len; index++) {
    const char* text = static_cast<const char*>(g_ptr_array_index(self->pending_shared_texts, index));
    fl_value_append_take(texts, fl_value_new_string(text));
  }

  g_autoptr(FlValue) payload = fl_value_new_map();
  fl_value_set_string_take(payload, "files", fl_value_ref(files));
  fl_value_set_string_take(payload, "texts", fl_value_ref(texts));

  g_ptr_array_set_size(self->pending_shared_file_paths, 0);
  g_ptr_array_set_size(self->pending_shared_texts, 0);
  return FL_METHOD_RESPONSE(fl_method_success_response_new(payload));
}

static void share_intent_method_call_handler(FlMethodChannel* channel,
                                             FlMethodCall* method_call,
                                             gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);

  g_autoptr(FlMethodResponse) response = nullptr;
  if (strcmp(method, kConsumePendingPayloadMethod) == 0) {
    response = consume_pending_shared_payload(self);
  } else if (strcmp(method, kConsumePendingFilesMethod) == 0) {
    response = consume_pending_shared_files(self);
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to send share intent response: %s", error->message);
  }
}

static void setup_share_intent_channel(MyApplication* self, FlView* view) {
  FlEngine* engine = fl_view_get_engine(view);
  FlBinaryMessenger* messenger = fl_engine_get_binary_messenger(engine);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->share_channel = fl_method_channel_new(messenger, kShareIntentChannel,
                                              FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->share_channel, share_intent_method_call_handler,
      g_object_ref(self), g_object_unref);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  gboolean icon_loaded = FALSE;
  g_autofree gchar* executable_path = g_file_read_link("/proc/self/exe", nullptr);
  if (executable_path != nullptr) {
    g_autofree gchar* executable_dir = g_path_get_dirname(executable_path);
    g_autofree gchar* icon_path =
        g_build_filename(executable_dir, "data", "flutter_assets", "assets",
                         "icon", "app_icon.png", nullptr);
    if (g_file_test(icon_path, G_FILE_TEST_EXISTS)) {
      gtk_window_set_default_icon_from_file(icon_path, nullptr);
      icon_loaded = gtk_window_set_icon_from_file(window, icon_path, nullptr);
    }
  }
  // Only fall back to icon-theme lookup if the bundled PNG could not be loaded.
  // Calling gtk_window_set_icon_name() unconditionally clears the pixbuf loaded
  // above and causes un-integrated AppImages to display a generic gear icon.
  if (!icon_loaded) {
    gtk_window_set_icon_name(window, APPLICATION_ID);
  }
  gtk_window_set_title(window, "DropNet");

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
    gtk_header_bar_set_title(header_bar, "DropNet");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "DropNet");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  // The Linux embedder now enables Impeller (OpenGL ES backend) by default.
  // That backend still renders incorrectly on many Linux GPU stacks (Mesa,
  // NVIDIA proprietary, VMs, hybrid laptops): flickering, torn/garbled
  // regions, black or stale frames, and broken BackdropFilter blurs, which
  // DropNet uses heavily. Use the mature Skia/OpenGL renderer instead.
  // FLUTTER_ENGINE_SWITCHES is ignored in release builds, so this has to be
  // decided here. DROPNET_ENABLE_IMPELLER=1 opts back in for testing; the
  // engine's own FLUTTER_LINUX_RENDERER=software remains a last-resort
  // fallback for machines without working OpenGL.
  const gchar* impeller_opt_in = g_getenv("DROPNET_ENABLE_IMPELLER");
  const gboolean enable_impeller =
      impeller_opt_in != nullptr &&
      (g_strcmp0(impeller_opt_in, "1") == 0 ||
       g_ascii_strcasecmp(impeller_opt_in, "true") == 0);
  // fl_dart_project_set_enable_impeller() only exists in newer engines (the
  // ones that default Impeller on). Resolve it at runtime so the runner still
  // builds and runs against older Flutter SDKs, which already default to Skia.
  using SetEnableImpellerFn = void (*)(FlDartProject*, gboolean);
  auto set_enable_impeller = reinterpret_cast<SetEnableImpellerFn>(
      dlsym(RTLD_DEFAULT, "fl_dart_project_set_enable_impeller"));
  if (set_enable_impeller != nullptr) {
    set_enable_impeller(project, enable_impeller);
  }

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
  setup_share_intent_channel(self, view);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);
  g_ptr_array_set_size(self->pending_shared_file_paths, 0);
  g_ptr_array_set_size(self->pending_shared_texts, 0);
  for (char** argument = *arguments + 1; argument != nullptr && *argument != nullptr; argument++) {
    const char* raw = *argument;
    if (raw == nullptr) {
      continue;
    }

    if (g_file_test(raw, static_cast<GFileTest>(G_FILE_TEST_EXISTS | G_FILE_TEST_IS_REGULAR))) {
      g_autofree gchar* canonical = g_canonicalize_filename(raw, nullptr);
      if (canonical == nullptr || *canonical == '\0') {
        continue;
      }
      gboolean duplicate = FALSE;
      for (guint index = 0; index < self->pending_shared_file_paths->len; index++) {
        const char* existing = static_cast<const char*>(g_ptr_array_index(self->pending_shared_file_paths, index));
        if (g_strcmp0(existing, canonical) == 0) {
          duplicate = TRUE;
          break;
        }
      }
      if (!duplicate) {
        g_ptr_array_add(self->pending_shared_file_paths, g_strdup(canonical));
      }
      continue;
    }

    g_autofree gchar* normalized_text = g_strdup(raw);
    if (normalized_text == nullptr) {
      continue;
    }
    g_strstrip(normalized_text);
    if (*normalized_text == '\0') {
      continue;
    }
    if (g_str_has_prefix(normalized_text, "--") || g_str_has_prefix(normalized_text, "-")) {
      continue;
    }

    gboolean duplicate = FALSE;
    for (guint index = 0; index < self->pending_shared_texts->len; index++) {
      const char* existing = static_cast<const char*>(g_ptr_array_index(self->pending_shared_texts, index));
      if (g_strcmp0(existing, normalized_text) == 0) {
        duplicate = TRUE;
        break;
      }
    }
    if (!duplicate) {
      g_ptr_array_add(self->pending_shared_texts, g_strdup(normalized_text));
    }
  }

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
  g_clear_object(&self->share_channel);
  g_clear_pointer(&self->pending_shared_file_paths, g_ptr_array_unref);
  g_clear_pointer(&self->pending_shared_texts, g_ptr_array_unref);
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

static void my_application_init(MyApplication* self) {
  self->pending_shared_file_paths =
      g_ptr_array_new_with_free_func(g_free);
  self->pending_shared_texts =
      g_ptr_array_new_with_free_func(g_free);
}

MyApplication* my_application_new() {
  // Set the program name and class to the application ID, which helps various
  // systems like GTK, Wayland and desktop environments map this running
  // application to its corresponding .desktop file. This ensures better
  // integration by allowing the application to be recognized beyond its
  // binary name.
  g_set_prgname(APPLICATION_ID);
  g_set_application_name("DropNet");
  gdk_set_program_class(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                      "application-id", APPLICATION_ID, "flags",
                                      G_APPLICATION_NON_UNIQUE, nullptr));
}
