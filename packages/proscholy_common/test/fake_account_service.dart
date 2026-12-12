import 'dart:async';

import 'package:proscholy_common/providers/account.dart';

const testAccount = Account(id: 'user', name: 'Uživatel', email: 'user@example.com');

// playlists of all accounts as server keeps them
class FakeServer {
  final playlists = <String, Map<String, RemotePlaylist>>{};
  final _changes = StreamController<void>.broadcast();

  List<RemotePlaylist> playlistsOf(Account account) => [...?playlists[account.id]?.values];

  RemotePlaylist? playlist(String syncId) => playlists[testAccount.id]?[syncId];

  List<String> names() => [
    for (final playlist in playlistsOf(testAccount))
      if (!playlist.isRemoved) playlist.data!['name'],
  ]..sort();
}

// signs in to `testAccount`, keeps playlists in `server`
class FakeAccountService implements AccountService {
  final FakeServer server;
  final _accountChanges = StreamController<Account?>.broadcast();
  Account? _current;

  FakeAccountService(this.server, {Account? account}) : _current = account;

  @override
  List<SignInMethod> get signInMethods => SignInMethod.values;

  @override
  Stream<Account?> accountChanges() async* {
    yield _current;
    yield* _accountChanges.stream;
  }

  @override
  Future<Account?> signIn(SignInMethod method) async {
    _accountChanges.add(_current = testAccount);
    return _current;
  }

  @override
  Future<void> signOut() async => _accountChanges.add(_current = null);

  @override
  Future<void> deleteAccount() async {
    server.playlists.remove(_current!.id);
    await signOut();
  }

  @override
  Stream<List<RemotePlaylist>> watchPlaylists(Account account) async* {
    yield server.playlistsOf(account);
    yield* server._changes.stream.map((_) => server.playlistsOf(account));
  }

  @override
  Future<void> putPlaylist(Account account, RemotePlaylist playlist) async {
    server.playlists.putIfAbsent(account.id, () => {})[playlist.syncId] = playlist;
    server._changes.add(null);
  }
}
