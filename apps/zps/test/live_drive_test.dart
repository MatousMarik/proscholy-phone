// runs against real Google Drive, only on demand:
// flutter test test/live_drive_test.dart --dart-define=ZPEVNIK_TARGET=ZPS --dart-define=LIVE_DRIVE=true
//
// requests need a token with scope `drive.appdata`, e.g. from OAuth Playground, the test reads it from the environment
// variable `DRIVE_ACCESS_TOKEN` (or a proxy adds it); it uses the app folder of the token's OAuth client and deletes the
// files it created
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:proscholy_common/models/playlist.dart';
import 'package:proscholy_common/models/user_text.dart';
import 'package:proscholy_common/providers/account.dart';
import 'package:proscholy_common/providers/playlists.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:zpevnik/google_drive_account_service.dart';

import 'phone.dart';

const _isLive = bool.fromEnvironment('LIVE_DRIVE');
const _filesUrl = 'https://www.googleapis.com/drive/v3/files';

// Czech letters with diacritics, the most likely to break
const _czechName = 'Mše – Štědrý večer, příliš žluťoučký kůň';
const _czechText = 'Úpěl ďábelské ódy: ěščřžýáíéůú ĚŠČŘŽÝÁÍÉŮÚ ďťň';

void main() {
  late http.Client client;

  Future<String> accessToken() async => Platform.environment['DRIVE_ACCESS_TOKEN'] ?? 'proxy-injected';

  Future<http.Response> get(String url) async {
    final response = await client.get(Uri.parse(url), headers: {'Authorization': 'Bearer ${await accessToken()}'});

    expect(response.statusCode, 200, reason: response.body);

    return response;
  }

  Future<List<Map<String, dynamic>>> listFiles() async {
    final response = await get('$_filesUrl?spaces=appDataFolder&fields=files(id,name,appProperties)&pageSize=1000');

    return [for (final file in jsonDecode(response.body)['files']) file as Map<String, dynamic>];
  }

  Future<void> deleteAllFiles() async {
    for (final file in await listFiles()) {
      await client.delete(
        Uri.parse('$_filesUrl/${file['id']}'),
        headers: {'Authorization': 'Bearer ${await accessToken()}'},
      );
    }
  }

  setUpAll(() async {
    if (!_isLive) return;

    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();

    // tests of Flutter block real HTTP requests
    HttpOverrides.global = null;

    final httpClient = HttpClient()..findProxy = HttpClient.findProxyFromEnvironment;
    client = IOClient(httpClient);

    // starts with empty app folder, so other files don't affect results
    await deleteAllFiles();
  });

  tearDownAll(() async {
    if (!_isLive) return;

    await deleteAllFiles();

    expect(await listFiles(), isEmpty);
  });

  test('playlist is stored, updated and removed in real Drive', () async {
    SharedPreferences.setMockInitialValues({});

    final service = GoogleDriveAccountService(
      await SharedPreferences.getInstance(),
      client: client,
      accessToken: accessToken,
    );
    const account = Account(id: 'live');
    final data = {
      'name': _czechName,
      'records': [
        {
          'rank': 0,
          'song_lyric': {'id': 1, 'accidentals': null, 'transposition': -2},
        },
        {
          'rank': 1,
          'custom_text': {'name': 'Ohlášky', 'content': _czechText},
        },
      ],
    };

    await service.putPlaylist(account, RemotePlaylist(syncId: 'live-1', data: data, updatedAt: 1));

    var files = await listFiles();
    expect(files, hasLength(1));
    expect(files.single['name'], 'playlist-live-1.json');
    expect(files.single['appProperties'], {'syncId': 'live-1', 'updatedAt': '1', 'deleted': 'false'});

    // what Drive sends back for the content, its charset decides how a client must decode it
    final media = await get('$_filesUrl/${files.single['id']}?alt=media');
    // ignore: avoid_print
    print('Content-Type of downloaded playlist: ${media.headers['content-type']}');
    expect(jsonDecode(utf8.decode(media.bodyBytes))['name'], _czechName);

    // a new service knows nothing about the file, as on other phone
    final otherService = GoogleDriveAccountService(
      await SharedPreferences.getInstance(),
      client: client,
      accessToken: accessToken,
    );
    var playlists = await otherService.watchPlaylists(account).first;
    expect(playlists.single.data, data);

    await service.putPlaylist(
      account,
      RemotePlaylist(syncId: 'live-1', data: {...data, 'name': 'Přejmenovaný'}, updatedAt: 2),
    );
    playlists = await otherService.watchPlaylists(account).first;
    expect(playlists.single.data!['name'], 'Přejmenovaný');
    expect(playlists.single.updatedAt, 2);
    // updated, not created again
    expect(await listFiles(), hasLength(1));

    await service.putPlaylist(account, const RemotePlaylist(syncId: 'live-1', data: null, updatedAt: 3));
    playlists = await otherService.watchPlaylists(account).first;
    expect(playlists.single.isRemoved, isTrue);

    await deleteAllFiles();
  }, skip: !_isLive);

  // the whole app logic: two phones, each with its own store, sync through real Drive
  test(
    'playlists travel between two phones through real Drive',
    () async {
      final first = await startPhoneWith(client, accessToken);
      final playlist = first.playlists.addPlaylist(Playlist.empty(_czechName));

      first.container.read(playlistProvider(playlist.id).notifier)
        ..addSongLyric(first.songLyric(1))
        ..addUserText(const UserText(name: 'Ohlášky', content: _czechText));
      first.playlists.toggleFavorite(first.songLyric(2));
      await syncDone();
      await syncDone();

      expect(first.syncState.error, isNull);
      expect(await listFiles(), hasLength(2));

      final second = await startPhoneWith(client, accessToken);
      await syncDone();

      expect(second.names(), [_czechName, 'Písně s hvězdičkou']..sort());
      expect(second.records(_czechName), [second.songLyric(1).name, 'Ohlášky']);
      expect(second.store.box<UserText>().getAll().single.content, _czechText);

      second.edit(_czechName).rename('Ranní mše');
      await syncDone();
      await syncDone();

      bringToForeground();
      await syncDone();
      await syncDone();

      expect(first.names(), ['Písně s hvězdičkou', 'Ranní mše']);

      first.edit('Ranní mše').remove();
      await syncDone();
      await syncDone();

      bringToForeground();
      await syncDone();
      await syncDone();

      expect(second.names(), ['Písně s hvězdičkou']);
      expect(first.syncState.error, isNull);
      expect(second.syncState.error, isNull);
    },
    skip: !_isLive,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
