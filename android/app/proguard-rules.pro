# Flutter engine & embedding
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }
-keepclassmembers class * {
    @io.flutter.embedding.engine.FlutterJNI *;
}

# DropNet Android entry points & dynamic icon aliases
-keep class com.dropnet.** { *; }
-keep class com.solusibejo.flutter_dynamic_icon_plus.** { *; }

# Optional Play Core deferred-component hooks inside Flutter embedding
-dontwarn com.google.android.play.core.**

# Compile-time-only annotations pulled by transitive AndroidX / ML Kit libs
-dontwarn com.google.errorprone.annotations.**
-dontwarn javax.annotation.**
