import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:proscholy_common/providers/account.dart';

// version of playlist documents, raise it when their format changes
const _schemaVersion = 1;

// accounts with Firebase Authentication, playlists are stored in Cloud Firestore as
// `users/{uid}/apps/zps/playlists/{syncId}`, see `ACCOUNTS.md`
class FirebaseAccountService implements AccountService {
  final _auth = FirebaseAuth.instance;
  final _firestore = FirebaseFirestore.instance;

  Future<void>? _googleSignInInitialization;

  @override
  List<SignInMethod> get signInMethods => [SignInMethod.google, if (Platform.isIOS) SignInMethod.apple];

  @override
  Stream<Account?> accountChanges() => _auth.userChanges().map(_account);

  @override
  Future<Account?> signIn(SignInMethod method) async {
    final credential = switch (method) {
      SignInMethod.google => await _signInWithGoogle(),
      SignInMethod.apple => await _signInWithApple(),
    };

    return _account(credential?.user);
  }

  @override
  Future<void> signOut() async {
    await _auth.signOut();

    // otherwise next sign in with Google would use the same account without asking
    if (_googleSignInInitialization != null) await GoogleSignIn.instance.signOut();
  }

  @override
  Future<void> deleteAccount() async {
    final user = _auth.currentUser;

    if (user == null) return;

    final playlists = await _playlists(user.uid).get();
    final batch = _firestore.batch();

    for (final playlist in playlists.docs) {
      batch.delete(playlist.reference);
    }

    await batch.commit();

    try {
      await user.delete();
    } on FirebaseAuthException catch (error) {
      if (error.code != 'requires-recent-login') rethrow;

      // deleting account needs fresh sign in
      final providerId = user.providerData.firstOrNull?.providerId;

      if (providerId == AppleAuthProvider.PROVIDER_ID) {
        await user.reauthenticateWithProvider(_appleAuthProvider);
      } else {
        final credential = await _googleCredential();

        if (credential == null) return;

        await user.reauthenticateWithCredential(credential);
      }

      await user.delete();
    }

    await signOut();
  }

  @override
  Stream<List<RemotePlaylist>> watchPlaylists(Account account) async* {
    var isServerStateKnown = false;

    await for (final snapshot in _playlists(account.id).snapshots(includeMetadataChanges: true)) {
      // cache might not have all playlists, e.g. on new device
      isServerStateKnown = isServerStateKnown || !snapshot.metadata.isFromCache;

      if (!isServerStateKnown) continue;

      yield [for (final document in snapshot.docs) _remotePlaylist(document)];
    }
  }

  @override
  Future<void> putPlaylist(Account account, RemotePlaylist playlist) {
    final data = playlist.data;

    return _playlists(account.id).doc(playlist.syncId).set({
      'schemaVersion': _schemaVersion,
      'updatedAt': playlist.updatedAt,
      'serverUpdatedAt': FieldValue.serverTimestamp(),
      'deleted': data == null,
      if (data != null) ...{'name': data['name'], 'records': data['records']},
    });
  }

  CollectionReference<Map<String, dynamic>> _playlists(String uid) =>
      _firestore.collection('users').doc(uid).collection('apps').doc('zps').collection('playlists');

  RemotePlaylist _remotePlaylist(DocumentSnapshot<Map<String, dynamic>> document) {
    final data = document.data()!;

    return RemotePlaylist(
      syncId: document.id,
      data: data['deleted'] == true ? null : {'name': data['name'], 'records': data['records']},
      updatedAt: data['updatedAt'],
    );
  }

  Account? _account(User? user) {
    if (user == null) return null;

    return Account(id: user.uid, name: user.displayName, email: user.email);
  }

  AppleAuthProvider get _appleAuthProvider => AppleAuthProvider()
    ..addScope('email')
    ..addScope('name');

  // returns null when user cancelled the sign in
  Future<UserCredential?> _signInWithApple() async {
    try {
      return await _auth.signInWithProvider(_appleAuthProvider);
    } on FirebaseAuthException catch (error) {
      if (error.code == 'canceled' || error.code == 'web-context-canceled') return null;

      rethrow;
    }
  }

  // returns null when user cancelled the sign in
  Future<UserCredential?> _signInWithGoogle() async {
    final credential = await _googleCredential();

    if (credential == null) return null;

    return _auth.signInWithCredential(credential);
  }

  Future<AuthCredential?> _googleCredential() async {
    // client ids are read from `google-services.json` and `GoogleService-Info.plist`
    await (_googleSignInInitialization ??= GoogleSignIn.instance.initialize());

    try {
      final googleAccount = await GoogleSignIn.instance.authenticate();

      return GoogleAuthProvider.credential(idToken: googleAccount.authentication.idToken);
    } on GoogleSignInException catch (error) {
      if (error.code == GoogleSignInExceptionCode.canceled) return null;

      rethrow;
    }
  }
}
