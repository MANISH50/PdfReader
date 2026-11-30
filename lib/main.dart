import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';

import 'app.dart';
import 'core/models/app_settings.dart';
import 'core/providers.dart';
import 'core/storage/app_storage.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(const [
      'Noto Sans',
      'Dancing Script',
      'Great Vibes',
      'Caveat',
    ], await rootBundle.loadString('assets/fonts/OFL.txt'));
  });
  await pdfrxFlutterInitialize();
  final dirs = await AppDirs.resolve();
  await TempFiles(dirs.temp).wipe(); // never keep scratch files across launches

  final raw = await JsonStore(dirs.data).read('settings');
  final settings = raw is Map<String, Object?> ? AppSettings.fromJson(raw) : const AppSettings();

  runApp(
    ProviderScope(
      overrides: [appDirsProvider.overrideWithValue(dirs), launchArgsProvider.overrideWithValue(args)],
      child: PdfReaderApp(showOnboarding: !settings.onboardingDone, startLocked: settings.appLock),
    ),
  );
}
