import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

// Google sign in of one user without the native plugin, the user allows access to Drive unless `allowsDrive` is false
class FakeGoogleSignIn extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  // number of next initializations that fail, e.g. offline
  var failingInitializations = 0;
  var allowsDrive = true;
  var signOutCount = 0;
  var disconnectCount = 0;

  @override
  Future<void> init(InitParameters params) async {
    if (failingInitializations > 0) {
      failingInitializations--;
      throw const GoogleSignInException(code: GoogleSignInExceptionCode.unknownError);
    }
  }

  @override
  Future<AuthenticationResults?> attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters params) =>
      Future.value();

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) async => const AuthenticationResults(
    user: GoogleSignInUserData(id: 'user', email: 'user@example.com', displayName: 'Uživatel'),
    authenticationTokens: AuthenticationTokenData(idToken: 'id-token'),
  );

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
    ClientAuthorizationTokensForScopesParameters params,
  ) async {
    if (allowsDrive) return const ClientAuthorizationTokenData(accessToken: 'token');

    // user declined the consent screen
    if (params.request.promptIfUnauthorized) {
      throw const GoogleSignInException(code: GoogleSignInExceptionCode.canceled);
    }

    return null;
  }

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) => Future.value();

  @override
  Future<void> signOut(SignOutParams params) async => signOutCount++;

  @override
  Future<void> disconnect(DisconnectParams params) async => disconnectCount++;
}
