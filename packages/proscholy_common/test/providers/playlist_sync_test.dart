import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proscholy_common/models/generated/objectbox.g.dart';
import 'package:proscholy_common/models/playlist.dart';
import 'package:proscholy_common/models/settings.dart';
import 'package:proscholy_common/models/song_lyric.dart';
import 'package:proscholy_common/models/user_text.dart';
import 'package:proscholy_common/models/utils.dart';
import 'package:proscholy_common/providers/account.dart';
import 'package:proscholy_common/providers/app_dependencies.dart';
import 'package:proscholy_common/providers/playlist_sync.dart';
import 'package:proscholy_common/providers/playlists.dart';
import 'package:proscholy_common/providers/settings.dart';
import 'package:proscholy_common/utils/data.dart';

import '../fake_account_service.dart';
import '../utils.dart';

// one device with its own store
class _Device {
  final ProviderContainer container;

  _Device(this.container);

  Playlists get playlists => container.read(playlistsProvider.notifier);

  Store get store => container.read(appDependenciesProvider).store;

  PlaylistSyncState get syncState => container.read(playlistSyncProvider);

  SongLyric songLyric(int id) => store.box<SongLyric>().get(id)!;

  Playlist playlistNamed(String name) => store.box<Playlist>().getAll().firstWhere((p) => p.name == name);

  PlaylistNotifier edit(String name) => container.read(playlistProvider(playlistNamed(name).id).notifier);

  Playlist create(String name, {List<int> songLyrics = const []}) {
    final playlist = playlists.addPlaylist(Playlist.empty(name));

    for (final id in songLyrics) {
      container.read(playlistProvider(playlist.id).notifier).addSongLyric(songLyric(id));
    }

    return playlist;
  }

  List<String> names() => [for (final playlist in store.box<Playlist>().getAll()) playlist.name]..sort();

  // names of records ordered by rank
  List<String> records(String name) => [
    for (final record in playlistRecords(store, playlistNamed(name).id))
      record.songLyric.target?.name ?? record.userText.target?.name ?? record.biblePassage.target!.displayName,
  ];
}

void main() {
  late FakeServer server;

  // `showsPlaylists` false: nothing showed playlists yet, so favorites playlist doesn't exist
  Future<_Device> createDevice({Account? account = testAccount, bool showsPlaylists = true}) async {
    final appDependencies = await createAppDependencies();
    final data = readTestData();

    await parseAndStoreData(appDependencies.store, data);
    await storeSongLyrics(appDependencies.store, readJsonList(data[SongLyric.fieldKey], mapper: SongLyric.fromJson));

    final container = createContainer(
      appDependencies,
      overrides: [accountServiceProvider.overrideWithValue(FakeAccountService(server, account: account))],
    );

    if (showsPlaylists) container.listen(playlistsProvider, (_, _) {});
    container.listen(playlistSyncProvider, (_, _) {});

    return _Device(container);
  }

  // waits for debounced reconciliation after local changes, and for its echo from server
  Future<void> sync() => Future.delayed(const Duration(milliseconds: 1500));

  setUp(() => server = FakeServer());

  test('playlists are uploaded and appear on other device', () async {
    final first = await createDevice();
    first.create('Mše', songLyrics: [1, 2]);
    first.playlists.toggleFavorite(first.songLyric(2));

    await sync();

    expect(server.names(), ['Mše', 'Písně s hvězdičkou']);
    expect(first.syncState.isEnabled, isTrue);
    expect(first.syncState.lastSyncedAt, isNotNull);
    expect(first.syncState.error, isNull);

    final second = await createDevice();

    await sync();

    expect(second.names(), first.names());
    expect(second.records('Mše'), first.records('Mše'));
    expect(second.records('Písně s hvězdičkou'), first.records('Písně s hvězdičkou'));
  });

  test('changes and removal are synced both ways', () async {
    final first = await createDevice();
    final second = await createDevice();

    first.create('Mše', songLyrics: [1]);
    await sync();

    second.edit('Mše').rename('Ranní mše');
    second.edit('Ranní mše').addUserText(const UserText(name: 'Ohlášky', content: 'text'));
    await sync();

    expect(first.names(), contains('Ranní mše'));
    expect(first.records('Ranní mše'), second.records('Ranní mše'));

    first.edit('Ranní mše').remove();
    await sync();

    expect(second.names(), isNot(contains('Ranní mše')));
    expect(server.names(), ['Písně s hvězdičkou']);
    // user text of removed playlist is removed too
    expect(second.store.box<UserText>().isEmpty(), isTrue);
  });

  test('first sign in merges favorites and does not duplicate the same playlist', () async {
    final first = await createDevice();
    first.create('Mše', songLyrics: [1, 2]);
    first.playlists.toggleFavorite(first.songLyric(1));
    await sync();

    // e.g. reinstalled app with playlist shared from the first device before
    final second = await createDevice(account: null);
    second.create('Mše', songLyrics: [1, 2]);
    second.create('Svatba', songLyrics: [2]);
    second.playlists.toggleFavorite(second.songLyric(2));

    await second.container.read(accountServiceProvider)!.signIn(SignInMethod.google);
    await sync();
    await sync();

    expect(second.names(), ['Mše', 'Písně s hvězdičkou', 'Svatba']);
    expect(first.names(), second.names());
    expect(server.names(), second.names());
    expect(first.records('Písně s hvězdičkou'), hasLength(2));
    expect(second.records('Písně s hvězdičkou'), first.records('Písně s hvězdičkou'));
  });

  test('different playlists with the same name are both kept', () async {
    final first = await createDevice();
    first.create('Mše', songLyrics: [1]);
    await sync();

    final second = await createDevice(account: null);
    second.create('Mše', songLyrics: [2]);

    await second.container.read(accountServiceProvider)!.signIn(SignInMethod.google);
    await sync();
    await sync();

    expect(second.names(), ['Mše', 'Mše (2)', 'Písně s hvězdičkou']);
    expect(first.names(), second.names());
    expect(first.records('Mše'), second.records('Mše'));
  });

  test('conflicting changes keep both versions', () async {
    final first = await createDevice();
    first.create('Mše', songLyrics: [1]);
    await sync();

    final second = await createDevice();
    await sync();

    // both devices change the playlist before they hear from each other
    final syncId = first.playlistNamed('Mše').syncId;
    server.playlists[testAccount.id]![syncId] = RemotePlaylist(
      syncId: syncId,
      data: {
        'name': 'Mše',
        'records': [
          {
            'rank': 0,
            'song_lyric': {'id': 1},
          },
          {
            'rank': 1,
            'custom_text': {'name': 'Ohlášky', 'content': 'text'},
          },
        ],
      },
      updatedAt: 1,
    );
    first.edit('Mše').addSongLyric(first.songLyric(2));
    await first.container.read(accountServiceProvider)!.putPlaylist(testAccount, server.playlist(syncId)!);
    await sync();
    await sync();

    expect(first.names(), ['Mše', 'Mše (kopie)', 'Písně s hvězdičkou']);
    expect(first.records('Mše'), [first.songLyric(1).name, 'Ohlášky']);
    expect(first.records('Mše (kopie)'), [first.songLyric(1).name, first.songLyric(2).name]);
    expect(second.names(), first.names());
  });

  // e.g. offline, the older version on server must not replace the change
  test('failed upload is retried', () async {
    final device = await createDevice();
    final accountService = device.container.read(accountServiceProvider)! as FakeAccountService;

    device.create('Mše', songLyrics: [1]);
    await sync();

    accountService.isOffline = true;
    device.edit('Mše').rename('Ranní mše');
    await sync();

    expect(device.syncState.error, isNotNull);

    server.refresh();
    await sync();

    expect(device.names(), contains('Ranní mše'));
    expect(server.names(), ['Mše', 'Písně s hvězdičkou']);

    accountService.isOffline = false;
    server.refresh();
    await sync();

    expect(server.names(), ['Písně s hvězdičkou', 'Ranní mše']);
    expect(device.names(), ['Písně s hvězdičkou', 'Ranní mše']);
    expect(device.syncState.error, isNull);
  });

  test('nothing is synced when signed out', () async {
    final device = await createDevice(account: null);
    device.create('Mše', songLyrics: [1]);

    await sync();

    expect(device.syncState.isEnabled, isFalse);
    expect(server.playlists, isEmpty);
    expect(device.playlistNamed('Mše').syncId, isEmpty);
  });

  test('duplicated playlist is a new playlist', () async {
    final device = await createDevice();
    device.create('Mše', songLyrics: [1]);
    await sync();

    device.edit('Mše').duplicate('Mše 2');
    await sync();

    expect(device.playlistNamed('Mše 2').syncId, isNot(device.playlistNamed('Mše').syncId));
    expect(server.names(), ['Mše', 'Mše 2', 'Písně s hvězdičkou']);
  });

  test('favorites from server are stored to favorites of new device', () async {
    final first = await createDevice();
    first.playlists.toggleFavorite(first.songLyric(1));
    await sync();

    final second = await createDevice(showsPlaylists: false);
    await sync();

    expect(second.names(), ['Písně s hvězdičkou']);
    expect(second.store.box<Playlist>().get(favoritesPlaylistId)!.syncId, favoritesSyncId);
    expect(second.records('Písně s hvězdičkou'), first.records('Písně s hvězdičkou'));
  });

  // they are shared by all playlists with the song lyric, so its playlists would change with them
  test('settings of song lyrics are not synced', () async {
    final device = await createDevice();
    device.create('Mše', songLyrics: [1]);
    await sync();

    final syncId = device.playlistNamed('Mše').syncId;
    final updatedAt = server.playlist(syncId)!.updatedAt;

    device.container.read(songLyricSettingsProvider(1).notifier).changeTransposition(2);
    await sync();

    expect(device.store.box<SongLyricSettingsModel>().getAll().single.transposition, 2);
    expect(server.playlist(syncId)!.updatedAt, updatedAt);
    expect(server.playlist(syncId)!.data!['records'][0]['song_lyric'], {'id': 1});
  });

  test('rename keeps sync id assigned after the playlist was loaded', () async {
    final device = await createDevice(account: null);
    final playlist = device.create('Mše');
    final box = device.store.box<Playlist>();

    device.container.listen(playlistProvider(playlist.id), (_, _) {});

    // e.g. sync assigned it just now, the provider doesn't have it yet
    box.put(box.get(playlist.id)!.copyWith(syncId: 'mse'));
    device.container.read(playlistProvider(playlist.id).notifier).rename('Ranní mše');

    expect(box.get(playlist.id)!.name, 'Ranní mše');
    expect(box.get(playlist.id)!.syncId, 'mse');
  });
}
