/// Native lifecycle and transport for Tuneberth's sole Android account and
/// download runtime. Domain protocols and UI facades live in the application.
library;

import 'package:shared_preferences_android/shared_preferences_android.dart';
import 'package:sqflite_android/sqflite_android.dart';

bool _ownerPluginsInitialized = false;

/// Establishes only the Dart platform factories used by the owner runtime.
/// Flutter may already have executed its generated Dart registrant when it
/// started this root isolate; native plugins are still explicitly whitelisted.
void initializeAndroidOwnerPlugins() {
  if (_ownerPluginsInitialized) return;
  SharedPreferencesAndroid.registerWith();
  SqfliteAndroid.registerWith();
  _ownerPluginsInitialized = true;
}
