# Accounts and playlist sync

Users of Zpěvník ProScholy.cz can sign in with Google (Android, iOS) or Apple (iOS) in Settings. Their playlists,
including favorite songs, are then backed up and kept in sync on every device where they are signed in. Signing in is
optional; without it the app works as before.

## How it works

- Sign in uses Firebase Authentication of the project `proscholycz`, the same one the apps use for Analytics
  (`lib/firebase_account_service.dart`).
- Playlists are stored in Cloud Firestore, one document per playlist (see [Data format](#data-format)).
- The sync logic itself is in `packages/proscholy_common/lib/providers/playlist_sync.dart` and does not depend on
  Firebase, the app provides `AccountService` (`packages/proscholy_common/lib/providers/account.dart`). EZ and EK don't
  provide it, so they don't show accounts.
- Each playlist has a `syncId` (UUID, `favorites` for favorite songs) that identifies it across devices. The device
  remembers what it agreed with the server during the last sync of every playlist (hash of the content and
  `updatedAt`), so it knows whether a playlist changed locally, on server, or both:
  - changed on one side: the change is applied to the other side;
  - removed on one side: it is removed on the other side, unless it was changed there in the meantime;
  - changed on both sides: the server version is kept and the local one is saved as a copy, `<name> (kopie)`;
  - favorite songs that differ on first sign in are merged.
- On first sign in on a device, a local playlist with the same name and content as one on server is matched to it
  instead of being duplicated; a different playlist with the same name is renamed to `<name> (2)`.
- Firestore keeps its own offline cache, so changes made offline are uploaded once the device is online.
- Signing out keeps playlists on the device. Deleting the account (Settings → Účet → Smazat účet, required by App
  Store) deletes the playlists on server and the Firebase user, local playlists are kept.

## Setup in Firebase console

These steps need owner access to the Firebase project `proscholycz` and can't be done in code:

1. **Authentication → Sign-in method**: enable **Google** and **Apple**.
   For Apple, the App ID `cz.proscholy.id.Zpevnik` must have the *Sign in with Apple* capability in Apple Developer;
   `ios/Runner/Runner.entitlements` already contains it.
2. **Project settings → Android app**: add SHA-1 and SHA-256 fingerprints of the upload key (`*.jks` in the root of
   the repository) and of the Play App Signing key (Play Console → Setup → App integrity). Then download the new
   `google-services.json` to `android/app/` (it gets an Android OAuth client).
3. **iOS**: `GoogleService-Info.plist` already contains `CLIENT_ID`, and `ios/Runner/Info.plist` has its
   `REVERSED_CLIENT_ID` as URL scheme. If the plist is downloaded again and the client changes, update the scheme.
4. **Firestore Database**: create the database (production mode, region e.g. `eur3`), then deploy the rules from this
   folder:

   ```bash
   firebase deploy --only firestore:rules --project proscholycz
   ```

5. Run `flutter pub get` and `pod install` in `ios/` (new pods: FirebaseAuth, FirebaseFirestore, GoogleSignIn).

## Data format

Path: `users/{uid}/apps/zps/playlists/{syncId}` where `uid` is the Firebase Authentication user id. The `zps`
segment keeps playlists of EZ/EK apart if they get accounts too, since song lyric ids belong to their databases.

```jsonc
{
  "schemaVersion": 1,
  "updatedAt": 1765537200000,          // ms since epoch on the device that made the change, identifies the change
  "serverUpdatedAt": <timestamp>,      // set by server, useful for sorting
  "deleted": false,                    // true for removed playlist, other fields are then missing
  "name": "Mše 24. 12.",
  "records": [                         // same format as shared `.proscholy` files
    { "rank": 0, "song_lyric": { "id": 123, "accidentals": 1, "transposition": -2 } },
    { "rank": 1, "custom_text": { "name": "Ohlášky", "content": "<quill delta json>" } },
    { "rank": 2, "bible_verse": { "book": 18, "chapter": 23, "start_verse": 1, "end_verse": 6, "text": "…" } }
  ]
}
```

- `song_lyric.id` is the id of the song lyric on zpevnik.proscholy.cz; `accidentals` and `transposition` are only
  present when the user changed them.
- `bible_verse.book` is the index into the list of bible books in the app (0 = 1 Mojžíšova).
- Favorite songs are the document `favorites` named `Písně s hvězdičkou`.
- Playlist order on a device is not synced.

### Using the data on the website

The website can sign in with the same Firebase project using the Firebase JS SDK (`signInWithPopup` with
`GoogleAuthProvider`/`OAuthProvider('apple.com')`, add the website domain to *Authentication → Settings → Authorized
domains*) and read or write the same documents. A client that writes must:

- generate a new UUID as `syncId` for a new playlist;
- write the whole document with a new `updatedAt` on every change (e.g. `Date.now()`, it only has to differ from the
  previous value);
- remove a playlist by writing `{ schemaVersion, updatedAt, serverUpdatedAt, deleted: true }`, not by deleting the
  document, so the apps remove it too;
- keep `name` unique among the playlists that are not removed.

The rules in `firestore.rules` allow every user to read and write only their own documents.

## Known limitations

- A failed connection to Firestore (e.g. rules not deployed) stops sync until the app is restarted; the error is
  shown in Settings.
- Apple sign-in tokens are not revoked when the account is deleted (Apple recommends it; it needs a Cloud Function
  calling Apple's revoke endpoint).
- Sign in with Apple is offered on iOS only.
