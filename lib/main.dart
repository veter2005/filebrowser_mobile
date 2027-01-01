import 'package:flutter/material.dart';

import 'src/app.dart';
import 'src/data/preferences_store.dart';
import 'src/media/audio_handler.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // PreferencesStore.create() is async (it awaits SharedPreferences). We resolve
  // it once here, before runApp, and inject the ready instance via
  // Provider.value in app.dart. This keeps the widget tree synchronous (no
  // FutureProvider loading gate) and matches the existing eager MultiProvider
  // bootstrap style (TransferService()..init(), AuthController()..bootstrap()).
  final prefs = await PreferencesStore.create();
  // Background audio (notification, lock screen, Android Auto) must exist
  // before any UI so a car head unit can bind to it on its own.
  final audio = await FbAudioHandler.init();
  runApp(FileBrowserApp(prefs: prefs, audio: audio));
}
