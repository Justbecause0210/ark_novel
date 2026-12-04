import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_prefs.dart';
import 'avatar.dart';
import 'incognito.dart';
import 'library.dart';
import 'reader/reader_bg.dart';
import 'settings.dart';
import 'shelf_options.dart';
import 'swipe.dart';
import 'updates.dart';

void refreshAllSyncedProviders(Object ref, {Set<String>? domains}) {
  void refresh(void Function(NotifierProvider<dynamic, dynamic>) invalidate, UpdateController Function() updates) {
    bool changed(String domain) => domains == null || domains.contains(domain);
    if (changed('lib')) invalidate(libraryProvider);
    if (changed('shelfOpts') || changed('shelfOrder') || changed('shelfTabOrder')) invalidate(shelfOptionsProvider);
    if (changed('updates')) updates().refreshDisplay();
    if (changed('avatar')) invalidate(avatarProvider);
    if (domains == null) invalidate(readerBgImageProvider);
    if (changed('p')) invalidate(appPrefsProvider);
    if (changed('r')) invalidate(readerPrefsProvider);
    if (domains == null) invalidate(swipePrefsProvider);
    if (changed('themeMode')) invalidate(themeModeProvider);
    if (changed('palette')) invalidate(paletteProvider);
    if (domains == null) invalidate(incognitoProvider);
  }

  if (ref is Ref) {
    refresh(ref.invalidate, () => ref.read(updateProvider.notifier));
  } else if (ref is WidgetRef) {
    refresh(ref.invalidate, () => ref.read(updateProvider.notifier));
  } else if (ref is ProviderContainer) {
    refresh(ref.invalidate, () => ref.read(updateProvider.notifier));
  } else {
    throw ArgumentError.value(ref, 'ref', 'Expected Ref, WidgetRef, or ProviderContainer');
  }
}
