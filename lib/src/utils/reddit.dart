import 'dart:math';

import 'package:interstellar/src/utils/utils.dart';

/// Reddit support for this personal fork.
///
/// Reddit is not a fediverse instance: there is exactly one host,
/// `reddit.com`, and all authenticated Data API calls go to
/// `oauth.reddit.com` with a bearer token. Unauthenticated traffic is
/// blocked by Reddit, so a Reddit account always needs a token.
///
/// Auth no longer uses a user-registered Reddit app: Reddit stopped
/// accepting new public API apps (Oct 31, 2026), so no new client ID can
/// be obtained. Instead the fork uses the official Android app's API:
///
/// * Anonymous (guest) reads use an application-only token from the
///   installed-client grant, authenticated as the Android app's client
///   ID. No login needed; public listings, post detail, comments and
///   search work. The personalised home feed and all writes need a user.
/// * Signed-in use exchanges the WebView session cookie for a user token
///   (`/auth/v2/oauth/access-token/session`). The session cookie is the
///   long-lived credential (months); the user token is short-lived and
///   is refreshed by re-exchanging the stored cookie. See
///   `lib/src/api/reddit_auth.dart`.
const String redditHost = 'reddit.com';
const String redditApiHost = 'oauth.reddit.com';
const String redditAuthHost = 'www.reddit.com';

/// The official Reddit Android app's OAuth client ID, used only for the
/// anonymous installed-client grant. It is the same public ID every
/// third-party Reddit client that does app-token auth uses (redlib etc.).
const String redditAndroidClientId = 'ohXpoqrZYub1kg';

/// User-Agent the official Android app sends.
String redditAndroidUserAgent() => 'Reddit/2026.1.0/Android 14';

/// Headers the official Android app sends on its API calls, keyed by a
/// per-install device ID. Reddit's app API accepts these from non-browser
/// clients; the www.reddit.com .json pages do not (they are blocked by
/// TLS fingerprint, which is why reads go to oauth.reddit.com instead).
Map<String, String> redditAppHeaders(String deviceId) => {
  'User-Agent': redditAndroidUserAgent(),
  'X-Reddit-Device-Id': deviceId,
  'client-vendor-id': deviceId,
  'X-Reddit-Retry': 'attempt=0, max=3',
  'X-Reddit-Compression': '1',
  'X-Reddit-QoS': 'down-rate-mbps=12.500',
  'X-Reddit-Media-Codecs': 'available-codecs=video/avc, video/hevc',
  'Device-Name': 'Google;Pixel 9 Pro',
  'X-Reddit-Http-QoS': 'GOOD',
  'Accept-Language': 'en-US',
};

/// A random device UUID, as the Android app sends for `device_id`,
/// `X-Reddit-Device-Id` and `client-vendor-id`.
String redditRandomDeviceId() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  // Set the version (4) and variant bits so it reads as a UUIDv4.
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

Uri get redditTokenEndpoint =>
    Uri.https(redditAuthHost, '/api/v1/access_token');

/// Exchange a WebView session cookie for a user OAuth token. Same
/// endpoint the official Android app uses; the session cookie goes in
/// the `Cookie` header and the body is a JSON scopes object.
Uri get redditSessionTokenEndpoint =>
    Uri.https(redditAuthHost, '/auth/v2/oauth/access-token/session');

/// Scopes requested when exchanging a session cookie for a user token.
const List<String> redditSessionScopes = [
  '*',
  'email',
  'pii',
  'adsread',
  'adsedit',
];

// ---------------------------------------------------------------------------
// IDs
//
// Reddit IDs are base36 strings (`t3_abc123` for posts, `t1_...` for
// comments, `t5_...` for subreddits, `t2_...` for users). Interstellar's
// models use `int` IDs everywhere, so Reddit IDs are converted with base36
// into a Dart int (64-bit, plenty for Reddit's IDs) and the original
// fullname (`t3_abc123`) is kept in the model's `apId` field whenever the
// API needs it back. When `apId` is missing, the fullname is rebuilt from
// the int with [redditFullname].
// ---------------------------------------------------------------------------

const String _base36Digits = '0123456789abcdefghijklmnopqrstuvwxyz';

int redditBase36ToInt(String base36) {
  var value = 0;
  for (final char in base36.toLowerCase().codeUnits) {
    final digit = _base36Digits.indexOf(String.fromCharCode(char));
    if (digit < 0) throw FormatException('Invalid base36: $base36');
    value = value * 36 + digit;
  }
  return value;
}

String redditIntToBase36(int value) {
  if (value == 0) return '0';
  var result = '';
  var remaining = value;
  while (remaining > 0) {
    result = _base36Digits[remaining % 36] + result;
    remaining ~/= 36;
  }
  return result;
}

/// `t3_abc123` -> `abc123` (the bare ID) and `t3` (the kind prefix).
(String kind, String id) redditSplitFullname(String fullname) {
  final parts = fullname.split('_');
  return (parts.first, parts.sublist(1).join('_'));
}

String redditFullname(String kind, int id) =>
    '${kind}_${redditIntToBase36(id)}';

/// Strip an Interstellar-style `@reddit.com` suffix (and a leading
/// `r/` / `u/`) from a community or user name for use in Reddit paths.
String redditStripInstance(String name) {
  var result = name;
  if (result.contains('@')) result = result.split('@').first;
  if (result.startsWith('r/')) result = result.substring(2);
  if (result.startsWith('u/')) result = result.substring(2);
  return result;
}

/// The bare base36 ID from a fullname, or from a bare ID already.
String redditBareId(String idOrFullname) => idOrFullname.contains('_')
    ? redditSplitFullname(idOrFullname).$2
    : idOrFullname;

/// int ID for a Reddit object, from its fullname or bare base36 ID.
int redditIdToInt(String idOrFullname) =>
    redditBase36ToInt(redditBareId(idOrFullname));

// ---------------------------------------------------------------------------
// Listing helpers
// ---------------------------------------------------------------------------

/// A Reddit listing is `{kind: 'Listing', data: {children: [...], after,
/// before}}`. Each child is `{kind: 't3'|'t1'|..., data: {...}}`.
List<JsonMap> redditListingChildren(JsonMap listingJson) {
  final data = listingJson['data'] as JsonMap?;
  final children = data?['children'] as List<dynamic>? ?? [];
  return children
      .map((child) => (child as JsonMap)['data']! as JsonMap)
      .toList();
}

String? redditListingAfter(JsonMap listingJson) =>
    (listingJson['data'] as JsonMap?)?['after'] as String?;

DateTime redditDateTimeFromEpoch(num seconds) =>
    DateTime.fromMillisecondsSinceEpoch(
      (seconds * 1000).toInt(),
      isUtc: true,
    ).toLocal();

/// Reddit escapes `&` as `&amp;` in preview/media URLs.
String redditUnescapeUrl(String url) => url
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>');
