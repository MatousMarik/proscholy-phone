import 'package:adaptive_dialog/adaptive_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:proscholy_common/components/section.dart';
import 'package:proscholy_common/components/sign_in_button.dart';
import 'package:proscholy_common/constants.dart';
import 'package:proscholy_common/providers/account.dart';
import 'package:proscholy_common/providers/playlist_sync.dart';

final _lastSyncFormat = DateFormat("d.M. 'v' H:mm");

// sign in to sync playlists, shown only in apps that support accounts
class AccountSection extends ConsumerStatefulWidget {
  const AccountSection({super.key});

  @override
  ConsumerState<AccountSection> createState() => _AccountSectionState();
}

class _AccountSectionState extends ConsumerState<AccountSection> {
  bool _isWorking = false;

  @override
  Widget build(BuildContext context) {
    final accountService = ref.watch(accountServiceProvider);

    if (accountService == null) return const SizedBox();

    final account = ref.watch(accountProvider).value;

    return Section(
      outsideTitle: 'Účet',
      margin: const EdgeInsets.all(kDefaultPadding),
      children: account == null ? _buildSignIn(accountService) : _buildSignedIn(accountService, account),
    );
  }

  List<Widget> _buildSignIn(AccountService accountService) {
    final textTheme = Theme.of(context).textTheme;

    return [
      Padding(
        padding: const EdgeInsets.all(kDefaultPadding),
        child: Text(
          'Přihlaste se a vaše playlisty se budou zálohovat do vašeho účtu a synchronizovat mezi všemi vašimi zařízeními.',
          style: textTheme.bodySmall,
        ),
      ),
      for (final method in accountService.signInMethods)
        Padding(
          padding: const EdgeInsets.fromLTRB(kDefaultPadding, 0, kDefaultPadding, kDefaultPadding),
          child: SignInButton(
            type: switch (method) {
              SignInMethod.google => SignInButtonType.google,
              SignInMethod.apple => SignInButtonType.apple,
            },
            onSignIn: _isWorking ? null : () => _run(() => accountService.signIn(method), 'Přihlášení se nezdařilo'),
          ),
        ),
    ];
  }

  List<Widget> _buildSignedIn(AccountService accountService, Account account) {
    final theme = Theme.of(context);
    final textTheme = theme.textTheme;
    final syncState = ref.watch(playlistSyncProvider);

    final String syncText;

    if (syncState.error != null) {
      syncText = 'Synchronizace se nezdařila, zkusíme to znovu později';
    } else if (syncState.isSyncing) {
      syncText = 'Synchronizuji playlisty…';
    } else if (syncState.lastSyncedAt != null) {
      syncText = 'Playlisty synchronizovány ${_lastSyncFormat.format(syncState.lastSyncedAt!)}';
    } else {
      syncText = 'Playlisty se synchronizují';
    }

    return [
      ListTile(
        leading: const Icon(Icons.account_circle_outlined),
        title: Text(account.name ?? account.email ?? 'Přihlášený uživatel', style: textTheme.bodyMedium),
        subtitle: Text(
          [if (account.name != null && account.email != null) account.email!, syncText].join('\n'),
          style: textTheme.bodySmall?.copyWith(color: syncState.error == null ? null : theme.colorScheme.error),
        ),
        trailing: syncState.isSyncing
            ? const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2))
            : Icon(syncState.error == null ? Icons.cloud_done_outlined : Icons.cloud_off_outlined),
        contentPadding: const EdgeInsets.symmetric(horizontal: kDefaultPadding),
      ),
      const Divider(),
      ListTile(
        title: Text('Odhlásit se', style: textTheme.bodyMedium),
        subtitle: Text('Playlisty zůstanou v tomto zařízení.', style: textTheme.bodySmall),
        trailing: const Icon(Icons.logout),
        onTap: _isWorking ? null : () => _run(accountService.signOut, 'Odhlášení se nezdařilo'),
        contentPadding: const EdgeInsets.symmetric(horizontal: kDefaultPadding),
      ),
      const Divider(),
      ListTile(
        title: Text('Smazat zálohu', style: textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error)),
        trailing: Icon(Icons.delete_outline, color: theme.colorScheme.error),
        onTap: _isWorking ? null : _deleteBackup,
        contentPadding: const EdgeInsets.symmetric(horizontal: kDefaultPadding),
      ),
    ];
  }

  Future<void> _deleteBackup() async {
    final result = await showOkCancelAlertDialog(
      context: context,
      title: 'Smazat zálohu?',
      message:
          'Zálohované playlisty budou smazány z vašeho účtu a aplikace se od něj odpojí. Playlisty v tomto zařízení '
          'zůstanou.',
      okLabel: 'Smazat',
      cancelLabel: 'Zrušit',
      isDestructiveAction: true,
    );

    if (result != OkCancelResult.ok) return;

    await _run(ref.read(playlistSyncProvider.notifier).deleteBackup, 'Smazání zálohy se nezdařilo');
  }

  Future<void> _run(Future<void> Function() action, String errorTitle) async {
    setState(() => _isWorking = true);

    try {
      await action();
    } catch (error) {
      if (mounted) {
        await showOkAlertDialog(context: context, title: errorTitle, message: '$error', okLabel: 'Ok');
      }
    } finally {
      if (mounted) setState(() => _isWorking = false);
    }
  }
}
