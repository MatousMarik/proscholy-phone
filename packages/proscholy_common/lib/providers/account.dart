import 'package:flutter/foundation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'generated/account.g.dart';

@immutable
class Account {
  final String id;
  final String? name;
  final String? email;

  const Account({required this.id, this.name, this.email});

  @override
  int get hashCode => id.hashCode;

  @override
  bool operator ==(Object other) => other is Account && id == other.id;
}

enum SignInMethod { google, apple }

// playlist as it is stored for the account
@immutable
class RemotePlaylist {
  final String syncId;
  // in the format of `playlistData`, null for removed playlist
  final Map<String, dynamic>? data;
  // milliseconds since epoch on the device that made the change, it identifies the change
  final int updatedAt;

  const RemotePlaylist({required this.syncId, required this.data, required this.updatedAt});

  bool get isRemoved => data == null;
}

// sign in and storage of synced playlists, the app provides it, e.g. with Google Drive
abstract class AccountService {
  // methods offered on current platform
  List<SignInMethod> get signInMethods;

  // emits current account right away and then on every change, null when signed out
  Stream<Account?> accountChanges();

  // returns null when user cancelled the sign in
  Future<Account?> signIn(SignInMethod method);

  Future<void> signOut();

  // removes stored playlists and signs out
  Future<void> deleteBackup();

  // emits all playlists of the account on every change, first event must reflect the state on server, so playlists
  // are not considered new just because they are not cached on the device yet
  Stream<List<RemotePlaylist>> watchPlaylists(Account account);

  // returned future completes once the playlist is saved on server, it fails when it could not be saved
  Future<void> putPlaylist(Account account, RemotePlaylist playlist);
}

// null when the app does not support accounts, apps that support them override it
@Riverpod(keepAlive: true)
AccountService? accountService(Ref ref) => null;

@Riverpod(keepAlive: true)
Stream<Account?> account(Ref ref) {
  final accountService = ref.watch(accountServiceProvider);

  if (accountService == null) return Stream.value(null);

  return accountService.accountChanges();
}
