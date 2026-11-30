import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfreader/app_router.dart';
import 'package:pdfreader/features/editor/signature/signature_pad_screen.dart';
import 'package:pdfreader/features/editor/signature/signature_store.dart';
import 'package:pdfreader/features/settings/app_lock.dart';

import 'helpers.dart';

void main() {
  appLockTests();
  testWidgets('empty Home offers Create and Link; Create sheet lists three ways', (tester) async {
    final h = Harness();
    await h.pump(tester, Routes.home);
    expect(find.byKey(const Key('home.emptyLink')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('home.emptyCreate')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('home.emptyCreate')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('create.images')), findsOneWidget);
    expect(find.byKey(const Key('create.document')), findsOneWidget);
    await tester.tap(find.byKey(const Key('create.text')));
    await tester.pumpAndSettle();
    expect(find.text('New PDF'), findsOneWidget);
    expect(find.byKey(const Key('create.blankCount')), findsOneWidget);
  });

  testWidgets('Link dialog shows the full https address and refuses http', (tester) async {
    final h = Harness();
    await h.pump(tester, Routes.home);
    await tester.ensureVisible(find.byKey(const Key('home.emptyLink')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('home.emptyLink')));
    // The dialog opens after an async clipboard read; wait for it.
    for (var i = 0; i < 50 && find.byKey(const Key('link.open')).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    final open = find.byKey(const Key('link.open'));
    expect(tester.widget<FilledButton>(open).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('link.field')), 'http://example.com/a.pdf');
    await tester.pump();
    expect(tester.widget<FilledButton>(open).onPressed, isNull);
    await tester.enterText(find.byKey(const Key('link.field')), 'example.com/docs/a.pdf');
    await tester.pump();
    expect(find.text('https://example.com/docs/a.pdf'), findsOneWidget);
    expect(tester.widget<FilledButton>(open).onPressed, isNotNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets('typed signature renders a non-empty PNG', (tester) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      final png = await renderTypedSignaturePng('Jane Doe', kSignatureFonts.first, const Color(0xFF000000));
      expect(png.length, greaterThan(200));
      expect(png.sublist(1, 4), 'PNG'.codeUnits);
    });
  });

  testWidgets('signature screen has Draw, Type and Image tabs; Save needs input', (tester) async {
    final store = SignatureStore(Directory.systemTemp.createTempSync('sig'));
    await tester.pumpWidget(MaterialApp(home: SignaturePadScreen(store: store)));
    await tester.pumpAndSettle();
    final save = find.byKey(const Key('signature.save'));
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
    await tester.tap(find.byKey(const Key('signature.tab.type')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('signature.typed')), 'Jane');
    await tester.pump();
    expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
    expect(find.text('Jane'), findsWidgets);
    await tester.tap(find.byKey(const Key('signature.tab.image')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('signature.choosePhoto')), findsOneWidget);
    expect(tester.widget<FilledButton>(save).onPressed, isNull);
  });
}

class _FakeAuth implements DeviceAuth {
  _FakeAuth(this.result);
  bool result;
  int calls = 0;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> authenticate(String reason) async {
    calls++;
    return result;
  }
}

void appLockTests() {
  testWidgets('app lock covers the app until authentication succeeds', (tester) async {
    final auth = _FakeAuth(false);
    await tester.pumpWidget(ProviderScope(
      overrides: [deviceAuthProvider.overrideWithValue(auth)],
      child: const MaterialApp(home: AppLockGate(startLocked: true, child: Text('secret content'))),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('appLock.screen')), findsOneWidget);
    expect(auth.calls, 1);
    auth.result = true;
    await tester.tap(find.byKey(const Key('appLock.unlock')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('appLock.screen')), findsNothing);
    expect(find.text('secret content'), findsOneWidget);
  });
}
