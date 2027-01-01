import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/app_localizations.dart';
import 'auth/auth_controller.dart';
import 'data/local_tree.dart';
import 'data/preferences_store.dart';
import 'media/audio_handler.dart';
import 'transfers/transfer_service.dart';
import 'ui/browser_screen.dart';
import 'ui/login_screen.dart';

class FileBrowserApp extends StatelessWidget {
  const FileBrowserApp({super.key, required this.prefs, required this.audio});

  /// Pre-resolved preferences store (see [main]); injected via Provider.value
  /// since its async creation is awaited during bootstrap, before runApp.
  final PreferencesStore prefs;

  /// Background audio service shared with the notification and Android Auto.
  final FbAudioHandler audio;

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<PreferencesStore>.value(value: prefs),
        Provider<FbAudioHandler>.value(value: audio),
        // One instance: the browser walks picked folders with it and the
        // transfer service reads their files and releases their grants.
        Provider<LocalTree>(create: (_) => ChannelLocalTree()),
        Provider<TransferService>(
          create: (ctx) =>
              TransferService(localTree: ctx.read<LocalTree>())..init(),
          dispose: (_, service) => service.dispose(),
        ),
        ChangeNotifierProvider<AuthController>(
          create: (ctx) {
            final auth = AuthController(
              prefs: prefs,
              onForget: ctx.read<TransferService>().purgeAll,
            );
            // Android Auto may browse only while the app is unlocked.
            auth.addListener(() => audio.attachClient(
                auth.stage == AuthStage.authenticated ? auth.client : null));
            return auth..bootstrap();
          },
        ),
      ],
      child: MaterialApp(
        onGenerateTitle: (ctx) => AppLocalizations.of(ctx).appTitle,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          useMaterial3: true,
        ),
        darkTheme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          brightness: Brightness.dark,
          useMaterial3: true,
        ),
        home: const _AuthGate(),
      ),
    );
  }
}

/// Routes between setup, lock, and the browser based on [AuthStage].
class _AuthGate extends StatelessWidget {
  const _AuthGate();

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthController>();
    switch (auth.stage) {
      case AuthStage.needsSetup:
        return const LoginScreen();
      case AuthStage.locked:
        return const LockScreen();
      case AuthStage.needsSource:
        return const SourceSelectScreen();
      case AuthStage.authenticated:
        return const BrowserScreen();
      case AuthStage.busy:
        return const Scaffold(
          body: Center(child: CircularProgressIndicator()),
        );
    }
  }
}
