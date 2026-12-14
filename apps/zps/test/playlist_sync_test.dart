import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:proscholy_common/models/playlist.dart';
import 'package:proscholy_common/models/user_text.dart';
import 'package:proscholy_common/providers/playlists.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_drive.dart';
import 'phone.dart';

void main() {
  late FakeDrive drive;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    sqfliteFfiInit();
  });

  setUp(() => drive = FakeDrive());

  Future<Phone> startPhone() => startPhoneWith(drive.client, () async => drive.validToken);

  test('playlists with Czech names and texts travel between phones', () async {
    final first = await startPhone();
    final playlist = first.playlists.addPlaylist(Playlist.empty('Mše – Štědrý večer'));

    first.container.read(playlistProvider(playlist.id).notifier)
      ..addSongLyric(first.songLyric(1))
      ..addUserText(const UserText(name: 'Ohlášky', content: 'Příliš žluťoučký kůň úpěl ďábelské ódy'));
    first.playlists.toggleFavorite(first.songLyric(2));
    await syncDone();

    expect(first.syncState.error, isNull);
    expect(first.syncState.lastSyncedAt, isNotNull);
    expect(drive.files, hasLength(2));

    final second = await startPhone();

    expect(second.names(), ['Mše – Štědrý večer', 'Písně s hvězdičkou']);
    expect(second.records('Mše – Štědrý večer'), [second.songLyric(1).name, 'Ohlášky']);
    expect(second.store.box<UserText>().getAll().single.content, 'Příliš žluťoučký kůň úpěl ďábelské ódy');
    expect(second.records('Písně s hvězdičkou'), [second.songLyric(2).name]);
  });

  test('changes and removal reach the other phone when it is opened', () async {
    final first = await startPhone();
    first.playlists.addPlaylist(Playlist.empty('Mše'));
    await syncDone();

    final second = await startPhone();
    second.edit('Mše').rename('Ranní mše');
    second.edit('Ranní mše').addSongLyric(second.songLyric(2));
    await syncDone();

    bringToForeground();
    await syncDone();

    expect(first.names(), ['Písně s hvězdičkou', 'Ranní mše']);
    expect(first.records('Ranní mše'), [first.songLyric(2).name]);

    first.edit('Ranní mše').remove();
    await syncDone();

    bringToForeground();
    await syncDone();

    expect(second.names(), ['Písně s hvězdičkou']);
    // removed playlist stays in Drive as removed, so phones that were offline remove it too
    expect(drive.files, hasLength(2));
  });

  test('change made while Drive was unreachable is uploaded later', () async {
    final phone = await startPhone();
    phone.playlists.addPlaylist(Playlist.empty('Mše'));
    await syncDone();

    drive.isFailing = true;
    phone.edit('Mše').rename('Ranní mše');
    await syncDone();

    expect(phone.syncState.error, isNotNull);

    bringToForeground();
    await syncDone();

    // older version in Drive did not replace the change
    expect(phone.names(), ['Písně s hvězdičkou', 'Ranní mše']);

    drive.isFailing = false;
    bringToForeground();
    await syncDone();

    expect(phone.syncState.error, isNull);
    expect(drive.files.values.map((file) => jsonDecode(file.content)['name']), contains('Ranní mše'));
  });
}
