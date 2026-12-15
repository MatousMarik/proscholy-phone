import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:proscholy_common/providers/account.dart';
import 'package:shared_preferences/shared_preferences.dart';

// hidden folder of the app in Google Drive of the user, the app sees only its own files there
const _driveAppDataScope = 'https://www.googleapis.com/auth/drive.appdata';

const _filesUrl = 'https://www.googleapis.com/drive/v3/files';
const _uploadUrl = 'https://www.googleapis.com/upload/drive/v3/files';

// version of playlist files, raise it when their format changes
const _schemaVersion = 1;

const _signedInKey = 'google_drive_signed_in';
const _refreshInterval = Duration(minutes: 5);

class DriveException implements Exception {
  final int statusCode;
  final String body;

  const DriveException(this.statusCode, this.body);

  @override
  String toString() => 'Google Drive odpověděl chybou $statusCode';
}

// sign in with Google, playlists are stored as files in the hidden app folder in Google Drive of the user, so there is
// no server of the app, see `ACCOUNTS.md`
class GoogleDriveAccountService implements AccountService {
  final SharedPreferences _sharedPreferences;
  final http.Client _client;
  // tests use their own token instead of signing in
  final Future<String> Function()? _testAccessToken;

  final _accountChanges = StreamController<Account?>.broadcast();
  Future<void>? _initialization;
  GoogleSignInAccount? _user;

  // files of playlists by their sync id, from the last listing
  final _files = <String, _PlaylistFile>{};
  // uploads run one after another, so a new playlist is not created twice
  Future<void> _uploads = Future.value();
  // number of finished uploads, and the number of the last upload of every playlist by its sync id, so a listing that
  // started before an upload finished doesn't bring back the previous version of the playlist
  int _uploadCount = 0;
  final _uploadNumbers = <String, int>{};

  GoogleDriveAccountService(
    this._sharedPreferences, {
    http.Client? client,
    @visibleForTesting Future<String> Function()? accessToken,
  }) : _client = client ?? http.Client(),
       _testAccessToken = accessToken;

  @override
  List<SignInMethod> get signInMethods => const [SignInMethod.google];

  @override
  Stream<Account?> accountChanges() async* {
    await _initialize();

    yield _account(_user);
    yield* _accountChanges.stream;
  }

  @override
  Future<Account?> signIn(SignInMethod method) async {
    await _initialize();

    GoogleSignInAccount? user;

    try {
      user = await GoogleSignIn.instance.authenticate(scopeHint: const [_driveAppDataScope]);

      // access to Drive is a separate consent on some platforms
      await user.authorizationClient.authorizeScopes(const [_driveAppDataScope]);
    } catch (error) {
      // user who didn't allow access to Drive stays signed out, sync wouldn't work
      if (user != null) await GoogleSignIn.instance.signOut().catchError((_) {});

      if (error is GoogleSignInException && error.code == GoogleSignInExceptionCode.canceled) return null;

      rethrow;
    }

    await _sharedPreferences.setBool(_signedInKey, true);
    _changeUser(user);

    return _account(user);
  }

  @override
  Future<void> signOut() async {
    await _initialize();
    await GoogleSignIn.instance.signOut();
    await _sharedPreferences.remove(_signedInKey);

    _changeUser(null);
  }

  @override
  Future<void> deleteBackup() async {
    await _initialize();

    // uploads that already started would create files after they are deleted
    await _uploads;

    // all files of the app, also older files of a playlist that was created twice
    for (final id in await _listFileIds()) {
      await _request('DELETE', Uri.parse('$_filesUrl/$id'));
    }

    // also revokes access of the app to Google Drive of the user
    await GoogleSignIn.instance.disconnect();
    await _sharedPreferences.remove(_signedInKey);

    _changeUser(null);
  }

  @override
  Stream<List<RemotePlaylist>> watchPlaylists(Account account) {
    late final StreamController<List<RemotePlaylist>> controller;
    Timer? timer;
    AppLifecycleListener? lifecycleListener;
    var isLoading = false;

    // Drive doesn't notify about changes, so it is checked on start, when the app is shown again and periodically
    Future<void> load() async {
      if (isLoading) return;

      isLoading = true;

      try {
        final playlists = await _loadPlaylists();

        if (!controller.isClosed) controller.add(playlists);
      } catch (error, stackTrace) {
        if (!controller.isClosed) controller.addError(error, stackTrace);
      } finally {
        isLoading = false;
      }
    }

    controller = StreamController(
      onListen: () {
        load();
        timer = Timer.periodic(_refreshInterval, (_) => load());
        lifecycleListener = AppLifecycleListener(onResume: load);
      },
      onCancel: () {
        timer?.cancel();
        lifecycleListener?.dispose();
      },
    );

    return controller.stream;
  }

  @override
  Future<void> putPlaylist(Account account, RemotePlaylist playlist) {
    final upload = _uploads.then((_) => _upload(playlist));

    _uploads = upload.catchError((_) {});

    return upload;
  }

  // initialization that failed, e.g. offline, is tried again next time
  Future<void> _initialize() {
    return _initialization ??= _initializeGoogleSignIn().onError((error, stackTrace) {
      _initialization = null;

      Error.throwWithStackTrace(error!, stackTrace);
    });
  }

  Future<void> _initializeGoogleSignIn() async {
    // client ids are read from `google-services.json` and `GoogleService-Info.plist`
    await GoogleSignIn.instance.initialize();

    GoogleSignIn.instance.authenticationEvents.listen((event) {
      switch (event) {
        // during sign in, the user is changed only once access to Drive is allowed
        case GoogleSignInAuthenticationEventSignIn(:final user):
          if (_sharedPreferences.getBool(_signedInKey) ?? false) _changeUser(user);
        case GoogleSignInAuthenticationEventSignOut():
          _changeUser(null);
      }
    }, onError: (_) {});

    // previous sign in is restored without asking, only if the user signed in before
    if (_sharedPreferences.getBool(_signedInKey) ?? false) {
      try {
        _user = await GoogleSignIn.instance.attemptLightweightAuthentication();
      } catch (_) {
        // e.g. offline, user stays signed out until next start
      }
    }
  }

  void _changeUser(GoogleSignInAccount? user) {
    if (user?.id == _user?.id) return;

    _user = user;
    _files.clear();
    _uploadNumbers.clear();
    _accountChanges.add(_account(user));
  }

  Account? _account(GoogleSignInAccount? user) {
    if (user == null) return null;

    return Account(id: user.id, name: user.displayName, email: user.email);
  }

  Future<List<RemotePlaylist>> _loadPlaylists() async {
    final uploadCount = _uploadCount;
    // playlists uploaded during the listing, the listing might have their previous version, so the uploaded one is used
    final uploadedSyncIds = <String>{};
    final files = [
      for (final file in await _listFiles())
        if ((_uploadNumbers[file.syncId] ?? 0) <= uploadCount) file,
    ];

    for (final MapEntry(key: syncId, value: number) in _uploadNumbers.entries) {
      if (number > uploadCount) uploadedSyncIds.add(syncId);
    }

    final playlists = <RemotePlaylist>[];

    // files whose content changed since the last listing are downloaded again
    final changedFiles = [
      for (final file in files)
        if (!file.isRemoved && _files[file.syncId]?.updatedAt != file.updatedAt) file,
    ];
    final contents = await Future.wait([
      for (final file in changedFiles) _request('GET', Uri.parse('$_filesUrl/${file.id}?alt=media')),
    ]);

    for (final (index, file) in changedFiles.indexed) {
      final content = jsonDecode(utf8.decode(contents[index].bodyBytes)) as Map<String, dynamic>;

      file.data = {'name': content['name'], 'records': content['records']};
    }

    for (final file in files) {
      // playlist that didn't change keeps its content from the last listing
      file.data ??= _files[file.syncId]?.data;
      _files[file.syncId] = file;

      playlists.add(_remotePlaylist(file));
    }

    for (final syncId in uploadedSyncIds) {
      playlists.add(_remotePlaylist(_files[syncId]!));
    }

    return playlists;
  }

  RemotePlaylist _remotePlaylist(_PlaylistFile file) {
    return RemotePlaylist(syncId: file.syncId, data: file.isRemoved ? null : file.data, updatedAt: file.updatedAt);
  }

  // only the latest file of every playlist, in case one was created twice, e.g. from two devices at once
  Future<List<_PlaylistFile>> _listFiles() async {
    final files = <String, _PlaylistFile>{};

    for (final fileJson in await _listFilesJson()) {
      final file = _PlaylistFile.fromJson(fileJson);

      if (file == null) continue;

      if ((files[file.syncId]?.updatedAt ?? -1) < file.updatedAt) files[file.syncId] = file;
    }

    return files.values.toList();
  }

  Future<List<String>> _listFileIds() async => [for (final fileJson in await _listFilesJson()) fileJson['id']];

  Future<List<Map<String, dynamic>>> _listFilesJson() async {
    final files = <Map<String, dynamic>>[];
    String? pageToken;

    do {
      final response = await _request(
        'GET',
        Uri.parse(_filesUrl).replace(
          queryParameters: {
            'spaces': 'appDataFolder',
            'fields': 'nextPageToken,files(id,appProperties)',
            'pageSize': '1000',
            'pageToken': ?pageToken,
          },
        ),
      );
      final json = jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;

      files.addAll([for (final fileJson in json['files'] as List) fileJson as Map<String, dynamic>]);

      pageToken = json['nextPageToken'];
    } while (pageToken != null);

    return files;
  }

  Future<void> _upload(RemotePlaylist playlist) async {
    final existingFile = _files[playlist.syncId];
    final metadata = {
      if (existingFile == null) ...{
        'name': 'playlist-${playlist.syncId}.json',
        'parents': ['appDataFolder'],
        'mimeType': 'application/json',
      },
      'appProperties': {
        'syncId': playlist.syncId,
        'updatedAt': '${playlist.updatedAt}',
        'deleted': '${playlist.isRemoved}',
      },
    };
    final content = {
      'schemaVersion': _schemaVersion,
      'updatedAt': playlist.updatedAt,
      'deleted': playlist.isRemoved,
      ...?playlist.data,
    };

    // metadata and content are uploaded together
    const boundary = 'proscholy_playlist';
    final body =
        '--$boundary\r\n'
        'Content-Type: application/json; charset=UTF-8\r\n\r\n'
        '${jsonEncode(metadata)}\r\n'
        '--$boundary\r\n'
        'Content-Type: application/json; charset=UTF-8\r\n\r\n'
        '${jsonEncode(content)}\r\n'
        '--$boundary--';

    final response = await _request(
      existingFile == null ? 'POST' : 'PATCH',
      Uri.parse(
        existingFile == null
            ? '$_uploadUrl?uploadType=multipart&fields=id'
            : '$_uploadUrl/${existingFile.id}?uploadType=multipart&fields=id',
      ),
      body: body,
      contentType: 'multipart/related; boundary=$boundary',
    );

    _files[playlist.syncId] = _PlaylistFile(
      id: jsonDecode(utf8.decode(response.bodyBytes))['id'],
      syncId: playlist.syncId,
      updatedAt: playlist.updatedAt,
      isRemoved: playlist.isRemoved,
    )..data = playlist.data;
    _uploadNumbers[playlist.syncId] = ++_uploadCount;
  }

  Future<http.Response> _request(String method, Uri url, {String? body, String? contentType}) async {
    var accessToken = await _accessToken();

    Future<http.Response> send() async {
      final request = http.Request(method, url)..headers['Authorization'] = 'Bearer $accessToken';

      if (body != null) {
        request.headers['Content-Type'] = contentType!;
        request.body = body;
      }

      return http.Response.fromStream(await _client.send(request));
    }

    var response = await send();

    // token might have expired, it is refreshed once
    if (response.statusCode == 401) {
      await _user?.authorizationClient.clearAuthorizationToken(accessToken: accessToken);
      accessToken = await _accessToken();
      response = await send();
    }

    if (response.statusCode >= 300) throw DriveException(response.statusCode, response.body);

    return response;
  }

  Future<String> _accessToken() async {
    if (_testAccessToken != null) return _testAccessToken();

    final user = _user;

    if (user == null) throw StateError('Uživatel není přihlášen');

    final authorization = await user.authorizationClient.authorizationForScopes(const [_driveAppDataScope]);

    // e.g. access was revoked in Google account settings
    if (authorization == null) throw StateError('Aplikace nemá přístup ke Google Disku, přihlaste se prosím znovu');

    return authorization.accessToken;
  }
}

class _PlaylistFile {
  final String id;
  final String syncId;
  final int updatedAt;
  final bool isRemoved;

  Map<String, dynamic>? data;

  _PlaylistFile({required this.id, required this.syncId, required this.updatedAt, required this.isRemoved});

  // null for file that is not a playlist
  static _PlaylistFile? fromJson(Map<String, dynamic> json) {
    final properties = json['appProperties'] as Map<String, dynamic>?;
    final syncId = properties?['syncId'] as String?;
    final updatedAt = int.tryParse(properties?['updatedAt'] ?? '');

    if (syncId == null || updatedAt == null) return null;

    return _PlaylistFile(
      id: json['id'],
      syncId: syncId,
      updatedAt: updatedAt,
      isRemoved: properties!['deleted'] == 'true',
    );
  }
}
