/// Public Ed25519 keys (base64, raw 32 bytes) of Udyoga's publisher. The
/// in-app updater installs a release only when its SHA256SUMS.txt carries a
/// valid signature (SHA256SUMS.txt.sig) by one of these keys; see
/// brahma_core's update_signing.dart. The release workflow signs with the
/// private half (the UPDATE_SIGNING_KEY repository secret) and then checks
/// the signature against this list, so a mismatched key fails the release.
///
/// PLACEHOLDER: the real public key is added by the maintainer before the
/// next release. Until then this build refuses every update, and the release
/// workflow's signature check fails. To make the key pair (keep the seed file
/// outside the repository):
///
///   `dart run brahma_core:sign_checksums --generate <seed file>`
///
/// Put the printed public key here and the seed file's content in the
/// UPDATE_SIGNING_KEY secret.
///
/// A new key goes next to the old one: ship a release that knows both,
/// then sign with the new one, and drop the old key in a later release.
const updateKeys = <String>['PLACEHOLDER-real-public-key-added-by-the-maintainer-before-release'];
