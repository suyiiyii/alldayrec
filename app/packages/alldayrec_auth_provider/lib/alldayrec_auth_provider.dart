import 'package:alldayrec_auth_contract/alldayrec_auth_contract.dart';

/// Default open-source account auth adapter factory.
///
/// Managed builds may override this package via `pubspec_overrides.yaml` without
/// modifying the open-source application code or `pubspec.yaml`.
AccountAuthAdapter createAccountAuthAdapter() => SelfHostedAuthAdapter();
