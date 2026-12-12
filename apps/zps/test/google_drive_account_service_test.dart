import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:proscholy_common/providers/account.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zpevnik/google_drive_account_service.dart';

const _account = Account(id: 'user');

// files in the app folder of Google Drive, answers requests the same way as Drive API v3
class _FakeDrive {
  final files = <String, ({Map<String, dynamic> appProperties, String content})>{};
  final requests = <String>[];
  var validToken = 'token';
  var isFailing = false;
  var _nextId = 0;

  late final client = MockClient(_handle);

  Map<String, dynamic> content(String syncId) =>
      jsonDecode(files.values.firstWhere((file) => file.appProperties['syncId'] == syncId).content);

  Future<http.Response> _handle(http.Request request) async {
    final path = request.url.path;

    requests.add('${request.method} $path${request.url.queryParameters['alt'] == 'media' ? ' media' : ''}');

    if (request.headers['Authorization'] != 'Bearer $validToken') return http.Response('', 401);
    if (isFailing) return http.Response('', 503);

    if (request.method == 'GET' && path == '/drive/v3/files') {
      expect(request.url.queryParameters['spaces'], 'appDataFolder');

      // two files per page, so paging is used
      final ids = files.keys.toList();
      final start = int.parse(request.url.queryParameters['pageToken'] ?? '0');
      final end = start + 2;

      return http.Response(
        jsonEncode({
          'files': [
            for (final id in ids.skip(start).take(2)) {'id': id, 'appProperties': files[id]!.appProperties},
          ],
          if (end < ids.length) 'nextPageToken': '$end',
        }),
        200,
      );
    }

    final id = path.split('/').last;

    switch (request.method) {
      case 'GET':
        return http.Response.bytes(utf8.encode(files[id]!.content), 200);
      case 'DELETE':
        files.remove(id);
        return http.Response('', 204);
      case 'POST' || 'PATCH':
        expect(request.headers['Content-Type'], startsWith('multipart/related; boundary='));

        final boundary = request.headers['Content-Type']!.split('boundary=').last;
        final parts = [
          for (final part in request.body.split('--$boundary'))
            if (part.contains('\r\n\r\n')) part.substring(part.indexOf('\r\n\r\n') + 4).trim(),
        ];
        final metadata = jsonDecode(parts[0]) as Map<String, dynamic>;
        final fileId = request.method == 'POST' ? 'file${_nextId++}' : id;

        if (request.method == 'POST') expect(metadata['parents'], ['appDataFolder']);

        files[fileId] = (appProperties: metadata['appProperties'], content: parts[1]);

        return http.Response(jsonEncode({'id': fileId}), 200);
    }

    return http.Response('', 404);
  }
}

void main() {
  late _FakeDrive drive;
  late GoogleDriveAccountService service;

  RemotePlaylist playlist(String syncId, String name, int updatedAt) => RemotePlaylist(
    syncId: syncId,
    data: {
      'name': name,
      'records': [
        {
          'rank': 0,
          'song_lyric': {'id': 1},
        },
      ],
    },
    updatedAt: updatedAt,
  );

  Future<List<RemotePlaylist>> load() => service.watchPlaylists(_account).first;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});

    drive = _FakeDrive();
    service = GoogleDriveAccountService(
      await SharedPreferences.getInstance(),
      client: drive.client,
      accessToken: () async => drive.validToken,
    );
  });

  test('playlist is created once and then updated', () async {
    await service.putPlaylist(_account, playlist('a', 'Mše', 1));
    await service.putPlaylist(_account, playlist('a', 'Ranní mše', 2));

    expect(drive.files, hasLength(1));
    expect(drive.content('a'), {
      'schemaVersion': 1,
      'updatedAt': 2,
      'deleted': false,
      'name': 'Ranní mše',
      'records': [
        {
          'rank': 0,
          'song_lyric': {'id': 1},
        },
      ],
    });
    expect(drive.requests, ['POST /upload/drive/v3/files', 'PATCH /upload/drive/v3/files/file0']);
  });

  // e.g. playlists uploaded from other device
  test('playlists are loaded from all pages, unchanged ones are not downloaded again', () async {
    for (var i = 0; i < 3; i++) {
      await service.putPlaylist(_account, playlist('$i', 'Playlist $i', 1));
    }

    // new device knows nothing about the files
    final otherDevice = GoogleDriveAccountService(
      await SharedPreferences.getInstance(),
      client: drive.client,
      accessToken: () async => drive.validToken,
    );

    final playlists = await otherDevice.watchPlaylists(_account).first;

    expect(
      playlists.map((playlist) => playlist.data!['name']),
      unorderedEquals(['Playlist 0', 'Playlist 1', 'Playlist 2']),
    );
    expect(playlists.first.updatedAt, 1);

    await service.putPlaylist(_account, playlist('1', 'Změněný', 2));
    drive.requests.clear();

    final reloaded = await otherDevice.watchPlaylists(_account).first;

    expect(reloaded.firstWhere((playlist) => playlist.syncId == '1').data!['name'], 'Změněný');
    expect(drive.requests.where((request) => request.endsWith('media')), ['GET /drive/v3/files/file1 media']);
  });

  test('removed playlist is kept as removed', () async {
    await service.putPlaylist(_account, playlist('a', 'Mše', 1));
    await service.putPlaylist(_account, const RemotePlaylist(syncId: 'a', data: null, updatedAt: 2));

    final playlists = await load();

    expect(playlists.single.isRemoved, isTrue);
    expect(playlists.single.updatedAt, 2);
    expect(drive.content('a')['deleted'], isTrue);
  });

  // e.g. two devices uploaded new playlist at once
  test('latest file of a playlist is used', () async {
    await service.putPlaylist(_account, playlist('a', 'Starší', 1));
    drive.files['other'] = (
      appProperties: {'syncId': 'a', 'updatedAt': '5', 'deleted': 'false'},
      content: jsonEncode({'name': 'Novější', 'records': []}),
    );
    // files of other apps or broken uploads are ignored
    drive.files['unknown'] = (appProperties: {}, content: '');

    final playlists = await load();

    expect(playlists.single.data!['name'], 'Novější');
  });

  test('expired token is refreshed', () async {
    var tokenRequests = 0;

    service = GoogleDriveAccountService(
      await SharedPreferences.getInstance(),
      client: drive.client,
      accessToken: () async => tokenRequests++ == 0 ? 'expired' : drive.validToken,
    );

    await service.putPlaylist(_account, playlist('a', 'Mše', 1));

    expect(drive.files, hasLength(1));
  });

  // sync keeps the upload pending and tries it again later
  test('failed upload fails the future and does not block next uploads', () async {
    drive.isFailing = true;

    await expectLater(service.putPlaylist(_account, playlist('a', 'Mše', 1)), throwsA(isA<DriveException>()));
    await expectLater(load(), throwsA(isA<DriveException>()));

    drive.isFailing = false;

    await service.putPlaylist(_account, playlist('a', 'Mše', 2));

    expect((await load()).single.updatedAt, 2);
  });
}
