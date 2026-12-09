import '../auth/cloud115_account.dart';

typedef OwnerDownloadIdentity = ({
  int epoch,
  int? generation,
  String? accountId,
});

/// Download ownership follows confirmed authorization, including while the
/// same account restores its profile or displays a new QR challenge. A visible
/// loading/error status alone must not turn a running job into user cancel.
final class OwnerDownloadAuthority {
  OwnerDownloadIdentity _identity = (
    epoch: 0,
    generation: null,
    accountId: null,
  );
  OwnerDownloadIdentity get identity => _identity;
  bool _accountScopeKnown = false;
  bool get accountScopeKnown => _accountScopeKnown;

  /// Returns whether already admitted work lost its account authority.
  bool observe(Cloud115Account account) {
    final before = _identity;
    final epoch = account.sessionEpoch;
    final generation = account.authorizationGeneration;
    final sameAuthorization =
        before.epoch == epoch && before.generation == generation;
    String? accountId;
    if (!account.disconnectPending &&
        generation != null &&
        account.hasCredentials) {
      if (account.isConnected) {
        accountId = account.user?.userId;
      } else if (sameAuthorization) {
        accountId = before.accountId;
      }
    }
    _identity = (epoch: epoch, generation: generation, accountId: accountId);
    _accountScopeKnown =
        !account.disconnectPending &&
        generation != null &&
        (accountId != null ||
            (!account.hasCredentials &&
                account.status == AuthStatus.disconnected));
    return before.epoch != epoch ||
        (before.accountId != null && before != _identity);
  }
}
