import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proscholy_common/models/playlist.dart';
import 'package:proscholy_common/providers/account.dart';
import 'package:proscholy_common/providers/playlists.dart';
import 'package:proscholy_common/providers/update.dart';

import '../fake_account_service.dart';
import '../utils.dart';

void main() {
  setUpAll(mockFirebase);

  // e.g. editors want to see their changes right away
  testWidgets('update can be requested', (tester) async {
    await pumpApp(tester, (await tester.runAsync(createAppDependencies))!, route: '/settings');

    await tester.ensureVisible(find.text('Aktualizovat písně'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Aktualizováno'), findsOneWidget);

    await tester.tap(find.text('Aktualizovat písně'));
    await tester.pump();

    expect(ProviderScope.containerOf(tester.element(find.byType(MaterialApp))).read(updateRequestsProvider), 1);
  });

  testWidgets('account section is hidden when the app does not support accounts', (tester) async {
    await pumpApp(tester, (await tester.runAsync(createAppDependencies))!, route: '/settings');

    expect(find.text('Účet'), findsNothing);
    expect(find.text('Přihlásit se účtem Google'), findsNothing);
  });

  // e.g. new phone, playlists from the old one are downloaded after sign in
  testWidgets('sign in syncs playlists, sign out keeps them', (tester) async {
    final server = FakeServer();
    final appDependencies = (await tester.runAsync(createAppDependencies))!;

    await pumpApp(
      tester,
      appDependencies,
      route: '/settings',
      overrides: [accountServiceProvider.overrideWithValue(FakeAccountService(server))],
    );
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    container.read(playlistsProvider.notifier).addPlaylist(Playlist.empty('Mše'));

    expect(find.text('Účet'), findsOneWidget);
    expect(find.text('Přihlásit se účtem Apple'), findsOneWidget);

    await tester.tap(find.text('Přihlásit se účtem Google'));
    await pumpUntil(tester, () => server.names().isNotEmpty);
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 700)));
    await tester.pumpAndSettle();

    expect(find.text('Uživatel'), findsOneWidget);
    expect(find.textContaining('Playlisty synchronizovány'), findsOneWidget);
    expect(server.names(), ['Mše', 'Písně s hvězdičkou']);

    await tester.tap(find.text('Odhlásit se'));
    await tester.pumpAndSettle();

    expect(find.text('Přihlásit se účtem Google'), findsOneWidget);
    expect(container.read(playlistsProvider).map((playlist) => playlist.name), ['Mše']);
  });

  testWidgets('backup can be deleted', (tester) async {
    final server = FakeServer();

    await pumpApp(
      tester,
      (await tester.runAsync(createAppDependencies))!,
      route: '/settings',
      overrides: [accountServiceProvider.overrideWithValue(FakeAccountService(server, account: testAccount))],
    );
    await pumpUntil(tester, () => server.names().isNotEmpty);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Smazat zálohu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Smazat'));
    await tester.pumpAndSettle();

    expect(server.playlists, isEmpty);
    expect(find.text('Přihlásit se účtem Google'), findsOneWidget);
  });
}
