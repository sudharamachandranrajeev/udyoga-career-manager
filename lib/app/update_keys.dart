/// The public Ed25519 key (base64, raw 32 bytes) of Udyoga's publisher. The
/// in-app updater installs a release only when its SHA256SUMS.txt carries a
/// valid signature (SHA256SUMS.txt.sig) by a key here, and the signed lines
/// `# app: udyoga` and `# version: <version>` match the release; see
/// brahma_core's update_signing.dart.
///
/// One key per app: Udyoga has its own key pair, never shared with another
/// app, so a key that leaks signs for one app only. The private half is this
/// repository's UPDATE_SIGNING_KEY secret. The release workflow signs with it
/// and then checks the signature against the declaration below, which its
/// signer reads strictly: keep exactly one such declaration, in this form,
/// with single-quoted keys only.
///
/// The key below was made on 2026-12-16; its seed is the UPDATE_SIGNING_KEY
/// secret and an offline copy. To make Udyoga's key pair, in a checkout of
/// brahma-life-suite, with the seed file outside any git folder:
///
/// ```
/// cd core/tool/signer
/// dart pub get
/// dart run bin/signer.dart --generate <seed file>
/// ```
///
/// Put the printed public key here and the seed file's content in this
/// repository's UPDATE_SIGNING_KEY secret.
///
/// A new key goes next to the old one: ship a release that knows both,
/// then sign with the new one, and drop the old key in a later release.
const updateKeys = <String>['TXQL5VLWc6KpoI7OxPSJrSxKqK5ObIGp4aKjDD5T5hw='];
