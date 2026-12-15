# Playlist backup and sync with Google account

Users of Zpěvník ProScholy.cz can sign in with their Google account in Settings. Their playlists, including favorite
songs, are then saved to their own Google Drive and kept in sync on every device where they are signed in. Signing in
is optional; without it the app works as before.

There is no server or database of the app: playlists are stored in the hidden app folder (`appDataFolder`) of the
user's Google Drive. Only this app can read it, it is not visible in Drive, it counts towards the user's Drive storage,
and the user can remove it in Drive (Settings → Manage apps) or with "Smazat zálohu" in the app.

## How it works

- Sign in uses the `google_sign_in` package and asks only for the scope `https://www.googleapis.com/auth/drive.appdata`
  (`lib/google_drive_account_service.dart`). The app calls Google Drive API v3 directly with the user's token.
- Every playlist is one file in the app folder (see [Data format](#data-format)). Drive doesn't notify about changes,
  so the app checks the folder on start, when it comes back to the foreground and every 5 minutes. Listing the files
  is one request; only files that changed since the last check are downloaded.
- The sync logic is in `packages/proscholy_common/lib/providers/playlist_sync.dart` and does not depend on Google, the
  app provides `AccountService` (`packages/proscholy_common/lib/providers/account.dart`). EZ and EK don't provide it,
  so they don't show the account section.
- Each playlist has a `syncId` (UUID, `favorites` for favorite songs) that identifies it across devices. The device
  remembers what it agreed with Drive during the last sync of every playlist (hash of the content and `updatedAt`), so
  it knows whether a playlist changed locally, in Drive, or both:
  - changed on one side: the change is applied to the other side;
  - removed on one side: it is removed on the other side, unless it was changed there in the meantime;
  - changed on both sides: the Drive version is kept and the local one is saved as a copy, `<name> (kopie)`;
  - favorite songs that differ on first sign in are merged.
- An upload counts as done only after Drive confirms it. If it fails (offline, app closed), it is tried again during
  the next sync, and the older version in Drive never replaces the local change.
- On first sign in on a device, a local playlist with the same name and content as one in Drive is matched to it
  instead of being duplicated; a different playlist with the same name is renamed to `<name> (2)`.
- Signing out keeps playlists on the device. "Smazat zálohu" deletes the files in Drive and revokes the app's access
  to the Google account; local playlists are kept.

## Setup in Google Cloud console

The apps already use the Google Cloud project behind Firebase project `proscholycz`, so its OAuth clients are in
`android/app/google-services.json` and `ios/Runner/GoogleService-Info.plist`. Someone with access to that project has
to:

1. **APIs & Services → Library**: enable **Google Drive API**.
2. **APIs & Services → OAuth consent screen**: set it up as *External*, add the scope `.../auth/drive.appdata`, and
   publish the app (while it is in *Testing*, only listed test users can sign in). Google may ask to verify the app's
   name, logo and privacy policy before it is shown to all users.
3. **Android**: add SHA-1 fingerprints of the upload key (`*.jks` in the root of the repository) and of the Play App
   Signing key (Play Console → Setup → App integrity) to the Android app in Firebase project settings, then download
   the new `google-services.json` to `android/app/`. Google sign-in on Android works only for apps whose signing key is
   registered.
4. **iOS**: nothing, `GoogleService-Info.plist` already contains `CLIENT_ID` and `ios/Runner/Info.plist` has its
   `REVERSED_CLIENT_ID` as URL scheme. If the plist is downloaded again and the client changes, update the scheme.
5. Run `flutter pub get` and `pod install` in `ios/` (new pod: GoogleSignIn).

No database, server or Firebase Authentication is needed.

## Data format

Files are in `appDataFolder`, named `playlist-<syncId>.json`, with `appProperties`
`{ "syncId": "<syncId>", "updatedAt": "<ms>", "deleted": "true" | "false" }`, so listing the files tells what changed.
Content:

```jsonc
{
  "schemaVersion": 1,
  "updatedAt": 1765537200000,          // ms since epoch on the device that made the change, identifies the change
  "deleted": false,                    // true for removed playlist, name and records are then missing
  "name": "Mše 24. 12.",
  "records": [                         // same format as shared `.proscholy` files
    { "rank": 0, "song_lyric": { "id": 123 } },
    { "rank": 1, "custom_text": { "name": "Ohlášky", "content": "<quill delta json>" } },
    { "rank": 2, "bible_verse": { "book": 18, "chapter": 23, "start_verse": 1, "end_verse": 6, "text": "…" } }
  ]
}
```

- `song_lyric.id` is the id of the song lyric on zpevnik.proscholy.cz. Unlike shared files, synced playlists have no
  `accidentals` and `transposition`: they are settings of the song lyric on the device, not of the playlist, so a
  change of them would change every playlist with the song lyric.
- `bible_verse.book` is the index into the list of bible books in the app (0 = 1 Mojžíšova).
- Favorite songs are the file of `syncId` `favorites`, named `Písně s hvězdičkou`.
- Playlist order on a device is not synced.

### Using the data on the website

The website can use the same files without a server: sign in with Google Identity Services in the browser, ask for the
`drive.appdata` scope with the web OAuth client of the same Google Cloud project (add the website to its authorized
JavaScript origins), and call Drive API v3 with the token. The app folder is tied to the Google Cloud project, not to
one OAuth client, so the website should see the same files as the apps (check this first with a test account). A client that writes must:

- generate a new UUID as `syncId` for a new playlist;
- write the whole file with a new `updatedAt` on every change, in the content and in `appProperties` (e.g.
  `Date.now()`, it only has to differ from the previous value);
- remove a playlist by writing it with `deleted: true` (and `appProperties.deleted` `"true"`), not by deleting the file,
  so the apps remove it too;
- keep `name` unique among the playlists that are not removed.

## Known limitations

- Changes from other devices appear when the app is opened or comes back to the foreground, or within 5 minutes, not
  instantly.
- Sign in with Apple is not offered, Apple accounts have no Google Drive. App Store guideline 4.8 asks for an
  alternative login when an app offers a third-party one; it has an exception for apps that use the login to access
  the user's content in that service, which is the case here, but App Review decides.
- Google sign-in was not tested on a real device during development. Drive storage and sync were tested against a fake
  Drive API (`test/google_drive_account_service_test.dart`, `test/playlist_sync_test.dart`, they run in CI) and once
  against real Google Drive with a token from OAuth Playground (`test/live_drive_test.dart`).

## Testing against real Google Drive

`test/live_drive_test.dart` runs the Drive storage and two phones syncing through real Drive. It is skipped unless
asked for:

1. Get an access token at https://developers.google.com/oauthplayground: enter the scope
   `https://www.googleapis.com/auth/drive.appdata` in *Input your own scopes*, authorize with a test Google account,
   then *Exchange authorization code for tokens*. It is free and valid for an hour, and it can only use the hidden app
   folder of the Playground's own OAuth client, not other files of the account.
2. Run it from this folder:

   ```bash
   DRIVE_ACCESS_TOKEN=<token> flutter test test/live_drive_test.dart --dart-define=ZPEVNIK_TARGET=ZPS --dart-define=LIVE_DRIVE=true
   ```

The test deletes all files in that app folder before and after it runs.
