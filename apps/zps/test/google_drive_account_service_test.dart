import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:proscholy_common/providers/account.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zpevnik/google_drive_account_service.dart';

import 'fake_drive.dart';
import 'fake_google_sign_in.dart';

const _account = Account(id: 'user');

void main() {
  late FakeDrive drive;
  late FakeGoogleSignIn googleSignIn;
  late SharedPreferences sharedPreferences;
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

    drive = FakeDrive();
    GoogleSignInPlatform.instance = googleSignIn = FakeGoogleSignIn();
    sharedPreferences = await SharedPreferences.getInstance();
    service = GoogleDriveAccountService(
      sharedPreferences,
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

  test('listing that started before an upload finished does not bring back the previous version', () async {
    await service.putPlaylist(_account, playlist('a', 'Mše', 1));

    // Drive lists the files before the upload, but answers after it
    drive.listingGate = Completer();
    final playlists = load();

    while (drive.listingCount == 0) {
      await Future<void>.delayed(Duration.zero);
    }

    await service.putPlaylist(_account, playlist('a', 'Ranní mše', 2));
    drive.listingGate!.complete();

    final [loaded] = await playlists;

    expect(loaded.updatedAt, 2);
    expect(loaded.data!['name'], 'Ranní mše');
  });

  test('deleting backup removes all files of the app, also of uploads that were running', () async {
    await service.putPlaylist(_account, playlist('a', 'Mše', 1));
    // the same playlist created from other device at the same time, and a file that is not a playlist
    drive.files['other'] = (appProperties: {'syncId': 'a', 'updatedAt': '0', 'deleted': 'false'}, content: '{}');
    drive.files['unknown'] = (appProperties: <String, dynamic>{}, content: '{}');

    final upload = service.putPlaylist(_account, playlist('b', 'Svatba', 2));

    await service.deleteBackup();
    await upload;

    expect(drive.files, isEmpty);
    expect(googleSignIn.disconnectCount, 1);
  });

  test('user who signs in and allows access to Drive is signed in', () async {
    final account = await service.signIn(SignInMethod.google);

    expect(account?.email, 'user@example.com');
    expect(sharedPreferences.getBool('google_drive_signed_in'), isTrue);
  });

  test('user who declines access to Drive stays signed out', () async {
    final accounts = <Account?>[];

    service.accountChanges().listen(accounts.add);
    googleSignIn.allowsDrive = false;

    expect(await service.signIn(SignInMethod.google), isNull);
    await pumpEventQueue();

    expect(accounts, [null]);
    expect(googleSignIn.signOutCount, 1);
    expect(sharedPreferences.getBool('google_drive_signed_in'), isNull);
  });

  test('failed initialization of Google sign in is tried again', () async {
    googleSignIn.failingInitializations = 1;

    await expectLater(service.signIn(SignInMethod.google), throwsA(isA<GoogleSignInException>()));
    expect((await service.signIn(SignInMethod.google))?.id, 'user');
  });
}
