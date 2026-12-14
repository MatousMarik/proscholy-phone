import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:proscholy_common/models/generated/objectbox.g.dart';
import 'package:proscholy_common/models/playlist.dart';
import 'package:proscholy_common/models/song_lyric.dart';
import 'package:proscholy_common/models/utils.dart';
import 'package:proscholy_common/providers/account.dart';
import 'package:proscholy_common/providers/app_dependencies.dart';
import 'package:proscholy_common/providers/playlist_sync.dart';
import 'package:proscholy_common/providers/playlists.dart';
import 'package:proscholy_common/utils/data.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:zpevnik/google_drive_account_service.dart';

// the same Google account on both phones
const phoneAccount = Account(id: 'user', name: 'Uživatel', email: 'user@example.com');

// song lyrics shared with tests of proscholy_common
const _testDataPath = '../../packages/proscholy_common/test/data/data.json';

var _storeCounter = 0;

// one phone with its own store and preferences, the app's real sync and Drive storage, only Google Drive is fake
class Phone {
  final ProviderContainer container;

  Phone(this.container);

  Store get store => container.read(appDependenciesProvider).store;

  Playlists get playlists => container.read(playlistsProvider.notifier);

  PlaylistSyncState get syncState => container.read(playlistSyncProvider);

  SongLyric songLyric(int id) => store.box<SongLyric>().get(id)!;

  Playlist playlistNamed(String name) => store.box<Playlist>().getAll().firstWhere((p) => p.name == name);

  PlaylistNotifier edit(String name) => container.read(playlistProvider(playlistNamed(name).id).notifier);

  List<String> names() => [for (final playlist in store.box<Playlist>().getAll()) playlist.name]..sort();

  List<String> records(String name) => [
    for (final record in playlistRecords(store, playlistNamed(name).id))
      record.songLyric.target?.name ?? record.userText.target!.name,
  ];
}

Future<Phone> startPhoneWith(http.Client client, Future<String> Function() accessToken) async {
  // new instance with its own values, as on other phone
  SharedPreferences.setMockInitialValues({});

  final store = await openStore(directory: 'memory:sync_${_storeCounter++}');
  final ftsDatabase = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
  final sharedPreferences = await SharedPreferences.getInstance();

  addTearDown(() async {
    await ftsDatabase.close();
    store.close();
  });

  final data = jsonDecode(File(_testDataPath).readAsStringSync())['data'];

  await parseAndStoreData(store, data);
  await storeSongLyrics(store, readJsonList(data[SongLyric.fieldKey], mapper: SongLyric.fromJson));

  final container = ProviderContainer(
    overrides: [
      appDependenciesProvider.overrideWithValue(
        AppDependencies(
          sharedPreferences: sharedPreferences,
          store: store,
          ftsDatabase: ftsDatabase,
          packageInfo: PackageInfo(appName: 'Zpěvník', packageName: 'test', version: '1.0.0', buildNumber: '1'),
        ),
      ),
      accountServiceProvider.overrideWithValue(
        GoogleDriveAccountService(sharedPreferences, client: client, accessToken: accessToken),
      ),
      // signed in already, Google sign in needs a real phone
      accountProvider.overrideWith((ref) => Stream.value(phoneAccount)),
    ],
  );

  addTearDown(container.dispose);

  // as in `main.dart` of the app
  container.listen(playlistSyncProvider, (_, _) {});
  container.listen(playlistsProvider, (_, _) {});

  await syncDone();

  return Phone(container);
}

// the app checks Drive again when it comes back to foreground
void bringToForeground() {
  final binding = TestWidgetsFlutterBinding.instance;

  binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

// waits for debounced sync and for requests to Google Drive
Future<void> syncDone() => Future.delayed(const Duration(milliseconds: 1500));
