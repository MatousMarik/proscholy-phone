import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:proscholy_common/models/bible_passage.dart';
import 'package:proscholy_common/models/generated/objectbox.g.dart';
import 'package:proscholy_common/models/playlist.dart';
import 'package:proscholy_common/models/playlist_record.dart';
import 'package:proscholy_common/models/user_text.dart';
import 'package:proscholy_common/providers/account.dart';
import 'package:proscholy_common/providers/app_dependencies.dart';
import 'package:proscholy_common/providers/playlists.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

part 'generated/playlist_sync.g.dart';

const favoritesSyncId = 'favorites';

const _syncedKeyPrefix = 'playlist_sync_';
const _debounceDuration = Duration(milliseconds: 500);

@immutable
class PlaylistSyncState {
  // false when signed out or the app doesn't support accounts
  final bool isEnabled;
  final bool isSyncing;
  final DateTime? lastSyncedAt;
  final Object? error;

  const PlaylistSyncState({this.isEnabled = false, this.isSyncing = false, this.lastSyncedAt, this.error});
}

// what this device and server agreed on during the last sync of a playlist
class _Synced {
  // hash of `playlistData` without settings of song lyrics, empty for removed playlist
  final String hash;
  final int updatedAt;
  // upload that server has not confirmed yet, e.g. the app was closed or offline, `base` is what was agreed before it
  final bool isPending;
  final _Synced? base;

  const _Synced(this.hash, this.updatedAt, {this.isPending = false, this.base});

  _Synced get confirmed => _Synced(hash, updatedAt);

  List<Object?> toJson() => [hash, updatedAt, isPending, base?.hash, base?.updatedAt];

  factory _Synced.fromJson(List<dynamic> json) => _Synced(
    json[0],
    json[1],
    isPending: json.length > 2 && json[2] == true,
    base: json.length > 4 && json[3] != null ? _Synced(json[3], json[4]) : null,
  );
}

// keeps playlists of signed in user in sync with the server
//
// every playlist is synced as a whole, so a change is either local, remote or both (conflict), compared to what was
// agreed during the last sync; removed playlists are kept on server as removed, so other devices remove them too
@Riverpod(keepAlive: true)
class PlaylistSync extends _$PlaylistSync {
  Store get _store => ref.read(appDependenciesProvider).store;

  Map<String, RemotePlaylist>? _remotePlaylists;
  Timer? _debounceTimer;
  bool _isReconciling = false;
  bool _isPaused = false;
  bool _hasPendingReconcile = false;
  // sync ids of playlists that are being uploaded, they are skipped until server answers
  final _uploading = <String>{};
  // changes with every sign in and sign out, so answers to uploads of previous account are ignored
  int _session = 0;

  @override
  PlaylistSyncState build() {
    final accountService = ref.watch(accountServiceProvider);
    final account = ref.watch(accountProvider).value;

    _remotePlaylists = null;
    _uploading.clear();
    _session++;
    _debounceTimer?.cancel();

    if (accountService == null || account == null) return const PlaylistSyncState();

    final subscriptions = [
      accountService.watchPlaylists(account).listen(
        (remotePlaylists) {
          _remotePlaylists = {for (final playlist in remotePlaylists) playlist.syncId: playlist};
          _reconcile(accountService, account);
        },
        onError: (Object error) => state = PlaylistSyncState(isEnabled: true, error: error),
      ),
      // new query for each stream, otherwise crashes (see `queryStore`)
      for (final stream in [
        _store.box<Playlist>().query().watch(),
        _store.box<PlaylistRecord>().query().watch(),
        _store.box<UserText>().query().watch(),
        _store.box<BiblePassage>().query().watch(),
      ])
        stream.listen((_) => _scheduleReconcile(accountService, account)),
    ];

    ref.onDispose(() {
      _debounceTimer?.cancel();

      for (final subscription in subscriptions) {
        subscription.cancel();
      }
    });

    return const PlaylistSyncState(isEnabled: true, isSyncing: true);
  }

  // deletes synced playlists on server and signs out, local playlists are kept
  Future<void> deleteBackup() async {
    final accountService = ref.read(accountServiceProvider);
    final account = ref.read(accountProvider).value;

    if (accountService == null || account == null) return;

    // otherwise playlists would be uploaded again once they are removed from server
    _isPaused = true;

    try {
      await accountService.deleteBackup();

      // playlists are merged as on the first sign in, if the user signs in again
      await ref.read(appDependenciesProvider).sharedPreferences.remove(_syncedKey(account));
    } finally {
      _isPaused = false;
    }
  }

  void _scheduleReconcile(AccountService accountService, Account account) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_debounceDuration, () => _reconcile(accountService, account));
  }

  // changes of store made during reconciliation schedule it again, it finds nothing to do then
  void _reconcile(AccountService accountService, Account account) {
    // nothing is known about server yet, so playlists would be considered new
    if (_remotePlaylists == null || _isPaused) return;

    if (_isReconciling) {
      _hasPendingReconcile = true;
      return;
    }

    _isReconciling = true;

    try {
      final puts = reconcile(_remotePlaylists!, account, uploading: _uploading);

      for (final put in puts) {
        _put(accountService, account, put);
      }

      if (_uploading.isEmpty) _synced();
    } catch (error, stackTrace) {
      debugPrintStack(stackTrace: stackTrace, label: '$error');
      state = PlaylistSyncState(isEnabled: true, lastSyncedAt: state.lastSyncedAt, error: error);
    } finally {
      _isReconciling = false;
    }

    if (_hasPendingReconcile) {
      _hasPendingReconcile = false;
      _reconcile(accountService, account);
    }
  }

  void _put(AccountService accountService, Account account, RemotePlaylist playlist) {
    final session = _session;

    _uploading.add(playlist.syncId);
    state = PlaylistSyncState(isEnabled: true, isSyncing: true, lastSyncedAt: state.lastSyncedAt);

    accountService
        .putPlaylist(account, playlist)
        .then(
          (_) {
            // account changed in the meantime
            if (session != _session) return;

            _uploading.remove(playlist.syncId);
            _remotePlaylists?[playlist.syncId] = playlist;

            final synced = _readSynced(account);

            if (synced[playlist.syncId]?.updatedAt == playlist.updatedAt) {
              synced[playlist.syncId] = synced[playlist.syncId]!.confirmed;
              _writeSynced(account, synced);
            }

            // playlist might have changed during upload
            if (_uploading.isEmpty) _scheduleReconcile(accountService, account);
          },
          onError: (Object error) {
            if (session != _session) return;

            // upload stays pending, so it is retried during next reconciliation
            _uploading.remove(playlist.syncId);
            state = PlaylistSyncState(isEnabled: true, lastSyncedAt: state.lastSyncedAt, error: error);
          },
        );
  }

  void _synced() => state = PlaylistSyncState(isEnabled: true, lastSyncedAt: DateTime.now());

  // applies remote changes to local playlists and returns local changes that should be sent to server
  @visibleForTesting
  List<RemotePlaylist> reconcile(
    Map<String, RemotePlaylist> remotePlaylists,
    Account account, {
    Set<String> uploading = const {},
  }) {
    final synced = _readSynced(account);
    final puts = <RemotePlaylist>[];

    // upload that is not on server is forgotten, so what was agreed before it decides what to do
    for (final MapEntry(key: syncId, value: entry) in [...synced.entries]) {
      if (!entry.isPending || uploading.contains(syncId)) continue;

      if (remotePlaylists[syncId]?.updatedAt == entry.updatedAt) {
        synced[syncId] = entry.confirmed;
      } else if (entry.base == null) {
        synced.remove(syncId);
      } else {
        synced[syncId] = entry.base!;
      }
    }

    var now = DateTime.now().millisecondsSinceEpoch;

    // each put gets unique time, as it identifies the change
    int nextUpdatedAt() => now++;

    void upload(String syncId, Map<String, dynamic>? data) {
      final put = RemotePlaylist(syncId: syncId, data: data, updatedAt: nextUpdatedAt());

      puts.add(put);
      synced[syncId] = _Synced(_hash(data), put.updatedAt, isPending: true, base: synced[syncId]);
    }

    void agree(RemotePlaylist remotePlaylist) =>
        synced[remotePlaylist.syncId] = _Synced(_hash(remotePlaylist.data), remotePlaylist.updatedAt);

    _store.runInTransaction(TxMode.write, () {
      // favorites playlist is created on first use, it must exist, so favorites from server are stored to it
      ref.read(favoritePlaylistProvider);
      _assignSyncIds(remotePlaylists);

      final localPlaylists = {for (final playlist in _store.box<Playlist>().getAll()) playlist.syncId: playlist};

      for (final syncId in {...localPlaylists.keys, ...remotePlaylists.keys}) {
        if (uploading.contains(syncId)) continue;

        final localPlaylist = localPlaylists[syncId];
        final remotePlaylist = remotePlaylists[syncId];
        final lastSynced = synced[syncId];

        final localData = localPlaylist == null ? null : _syncedData(localPlaylist);
        final localHash = _hash(localData);

        // never synced or removed on server without leaving a removed playlist, e.g. by hand in console
        if (remotePlaylist == null) {
          upload(syncId, localData);
          continue;
        }

        final remoteHash = _hash(remotePlaylist.data);
        final isLocalChanged = lastSynced == null || localHash != lastSynced.hash;
        final isRemoteChanged = lastSynced == null || remotePlaylist.updatedAt != lastSynced.updatedAt;

        if (localHash == remoteHash) {
          agree(remotePlaylist);
        } else if (localPlaylist == null) {
          if (lastSynced != null && lastSynced.hash.isNotEmpty && !isRemoteChanged) {
            // removed on this device
            upload(syncId, null);
          } else {
            // new on server, or changed there after it was removed here, the change is kept
            _storeRemote(remotePlaylist, null);
            agree(remotePlaylist);
          }
        } else if (remotePlaylist.isRemoved) {
          if (isLocalChanged) {
            // changed here after it was removed on other device, the change is kept
            upload(syncId, localData);
          } else {
            _remove(localPlaylist);
            agree(remotePlaylist);
          }
        } else if (!isRemoteChanged) {
          upload(syncId, localData);
        } else if (!isLocalChanged) {
          _storeRemote(remotePlaylist, localPlaylist);
          agree(remotePlaylist);
        } else if (localPlaylist.isFavorites) {
          // e.g. first sign in on device that already has favorite songs
          final mergedData = _mergeRecords(remotePlaylist.data!, localData!);

          _storeRemote(RemotePlaylist(syncId: syncId, data: mergedData, updatedAt: 0), localPlaylist);
          upload(syncId, mergedData);
        } else {
          // changed both here and on other device, both versions are kept
          final copy = ref
              .read(playlistsProvider.notifier)
              .addPlaylist(
                Playlist.empty(_uniqueName('${localPlaylist.name} (kopie)', remotePlaylists)).copyWith(
                  syncId: const Uuid().v4(),
                ),
              );

          storePlaylistRecords(ref, copy, localData!['records']);
          _storeRemote(remotePlaylist, localPlaylist);
          agree(remotePlaylist);
          upload(copy.syncId, _syncedData(copy));
        }
      }
    });

    _writeSynced(account, synced);

    return puts;
  }

  // playlists that were never synced get sync id, if the same playlist is on server already, e.g. it was shared from
  // other device or the app was reinstalled, its sync id is used, so it is not duplicated
  void _assignSyncIds(Map<String, RemotePlaylist> remotePlaylists) {
    final box = _store.box<Playlist>();
    final playlists = box.getAll();
    final localSyncIds = {for (final playlist in playlists) playlist.syncId};
    final remoteOnlyPlaylists = [
      for (final remotePlaylist in remotePlaylists.values)
        if (!remotePlaylist.isRemoved && !localSyncIds.contains(remotePlaylist.syncId)) remotePlaylist,
    ];

    for (final playlist in playlists.where((playlist) => playlist.syncId.isEmpty)) {
      if (playlist.isFavorites) {
        box.put(playlist.copyWith(syncId: favoritesSyncId));
        continue;
      }

      final localHash = _hash(_syncedData(playlist));
      final samePlaylist = remoteOnlyPlaylists.firstWhereOrNull(
        (remotePlaylist) => _hash(remotePlaylist.data) == localHash,
      );

      if (samePlaylist != null) {
        remoteOnlyPlaylists.remove(samePlaylist);
        box.put(playlist.copyWith(syncId: samePlaylist.syncId));
      } else if (remoteOnlyPlaylists.any((remotePlaylist) => remotePlaylist.data!['name'] == playlist.name)) {
        // other playlist with the same name will be added from server
        box.put(playlist.copyWith(syncId: const Uuid().v4(), name: _uniqueName(playlist.name, remotePlaylists)));
      } else {
        box.put(playlist.copyWith(syncId: const Uuid().v4()));
      }
    }
  }

  Map<String, dynamic> _syncedData(Playlist playlist) => playlistData(_store, playlist, withSongLyricSettings: false);

  // creates or replaces local playlist with the remote one
  void _storeRemote(RemotePlaylist remotePlaylist, Playlist? localPlaylist) {
    final data = remotePlaylist.data!;
    var name = data['name'] as String;

    // playlist names are unique
    if (_store.box<Playlist>().getAll().any((playlist) => playlist.name == name && playlist.id != localPlaylist?.id)) {
      name = _uniqueName(name, const {});
    }

    Playlist playlist;

    if (localPlaylist == null) {
      playlist = ref
          .read(playlistsProvider.notifier)
          .addPlaylist(Playlist.empty(name).copyWith(syncId: remotePlaylist.syncId));
    } else {
      removePlaylistRecords(_store, playlistRecords(_store, localPlaylist.id));

      playlist = localPlaylist.isFavorites ? localPlaylist : localPlaylist.copyWith(name: name);
      _store.box<Playlist>().put(playlist);
    }

    storePlaylistRecords(ref, playlist, data['records']);

    ref.invalidate(playlistProvider(playlist.id));
  }

  void _remove(Playlist playlist) {
    removePlaylistRecords(_store, playlistRecords(_store, playlist.id));
    _store.box<Playlist>().remove(playlist.id);

    ref.invalidate(playlistProvider(playlist.id));
    ref.invalidate(playlistsProvider);
  }

  // name that is not used by local playlist nor remote one
  String _uniqueName(String name, Map<String, RemotePlaylist> remotePlaylists) {
    final names = {
      for (final playlist in _store.box<Playlist>().getAll()) playlist.name,
      for (final remotePlaylist in remotePlaylists.values)
        if (!remotePlaylist.isRemoved) remotePlaylist.data!['name'],
    };

    var uniqueName = name;

    for (var i = 2; names.contains(uniqueName); i++) {
      uniqueName = '$name ($i)';
    }

    return uniqueName;
  }

  // records of `remoteData` followed by records of `localData` that are not in it
  Map<String, dynamic> _mergeRecords(Map<String, dynamic> remoteData, Map<String, dynamic> localData) {
    final records = [for (final record in remoteData['records']) Map<String, dynamic>.from(record)];
    final recordHashes = {for (final record in records) _hash(_withoutRank(record))};
    var rank = records.map((record) => record['rank'] as int).fold(-1, (a, b) => a > b ? a : b) + 1;

    for (final record in localData['records']) {
      if (recordHashes.contains(_hash(_withoutRank(record)))) continue;

      records.add({...record, 'rank': rank++});
    }

    return {...remoteData, 'records': records};
  }

  String _syncedKey(Account account) => '$_syncedKeyPrefix${account.id}';

  Map<String, _Synced> _readSynced(Account account) {
    final json = ref.read(appDependenciesProvider).sharedPreferences.getString(_syncedKey(account));

    if (json == null) return {};

    return {
      for (final MapEntry(:key, :value) in (jsonDecode(json) as Map<String, dynamic>).entries)
        key: _Synced.fromJson(value),
    };
  }

  void _writeSynced(Account account, Map<String, _Synced> synced) {
    ref
        .read(appDependenciesProvider)
        .sharedPreferences
        .setString(
          _syncedKey(account),
          jsonEncode({
            for (final MapEntry(:key, :value) in synced.entries) key: value.toJson(),
          }),
        );
  }
}

Map<String, dynamic> _withoutRank(Map<String, dynamic> record) => {...record}..remove('rank');

// hash of data with keys sorted, as server doesn't keep their order, empty for removed playlist
String _hash(Object? data) {
  if (data == null) return '';

  return sha1.convert(utf8.encode(jsonEncode(_canonical(data)))).toString();
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((key) => key as String).toList()..sort();

    return {for (final key in keys) key: _canonical(value[key])};
  } else if (value is List) {
    return [for (final item in value) _canonical(item)];
  }

  return value;
}
