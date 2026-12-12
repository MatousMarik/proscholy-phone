// GENERATED CODE - DO NOT MODIFY BY HAND

part of '../playlist_sync.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning

@ProviderFor(PlaylistSync)
final playlistSyncProvider = PlaylistSyncProvider._();

final class PlaylistSyncProvider
    extends $NotifierProvider<PlaylistSync, PlaylistSyncState> {
  PlaylistSyncProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'playlistSyncProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$playlistSyncHash();

  @$internal
  @override
  PlaylistSync create() => PlaylistSync();

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(PlaylistSyncState value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<PlaylistSyncState>(value),
    );
  }
}

String _$playlistSyncHash() => r'ba9ce5bc138efe0d3f60d37c0365bd304fa3feac';

abstract class _$PlaylistSync extends $Notifier<PlaylistSyncState> {
  PlaylistSyncState build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<PlaylistSyncState, PlaylistSyncState>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<PlaylistSyncState, PlaylistSyncState>,
              PlaylistSyncState,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
  }
}
