import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:interstellar/src/api/client.dart';
import 'package:interstellar/src/utils/globals.dart';
import 'package:interstellar/src/utils/reddit.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Reddit auth for the fork: the official Android app's API, without a
/// user-registered Reddit app.
///
/// Reddit stopped accepting new public API apps (Oct 31, 2026), so the
/// fork's old user-OAuth code flow is dead. Instead:
///
/// * Guest reads use an application-only token from the installed-client
///   grant, authenticated as the Android app's client ID. It is
///   read-only and covers public data: subreddit feeds, popular, all,
///   post detail, comments, search. No login needed.
/// * Signed-in use exchanges the WebView session cookie for a user token
///   (`/auth/v2/oauth/access-token/session`). The session cookie is the
///   long-lived credential (months); the user token is short-lived and
///   is refreshed by re-exchanging the stored cookie. The user token
///   covers everything, including the personalised home feed (`/best`),
///   saved posts, and writes (vote, comment, save).
///
/// Both tokens go to `oauth.reddit.com`, the app API, which accepts
/// non-browser clients. The `www.reddit.com` `.json` pages do not: Reddit
/// blocks them by TLS fingerprint, and the app's HTTP stack is not a
/// browser. That is why reads go to the app API instead of the website.
class RedditHttpClient extends http.BaseClient {
  new({
    required this.inner,
    required this.sessionCookie,
    String? initialUserToken,
    DateTime? userTokenExpiry,
    this.onUserTokenRefreshed,
  }) {
    _userToken = initialUserToken;
    _userTokenExpiry = userTokenExpiry;
  }

  /// The underlying client (normally `appHttpClient`).
  final http.Client inner;

  /// The stored WebView session cookie (`reddit_session=...; ...`) for a
  /// signed-in account, or null for a guest account.
  final String? sessionCookie;

  /// Called with a freshly exchanged user token so the controller can
  /// persist it on the account. Null when the account is a guest.
  final void Function(String token, DateTime expiry)? onUserTokenRefreshed;

  /// True when the account is signed in (a session cookie is stored).
  bool get isSignedIn => sessionCookie != null && sessionCookie!.isNotEmpty;

  final String _deviceId = redditRandomDeviceId();

  String? _anonymousToken;
  DateTime? _anonymousExpiry;
  String? _userToken;
  DateTime? _userTokenExpiry;

  // A token is treated as expired a minute before it really is, so a
  // request never goes out on a token that dies mid-flight.
  bool _isExpired(DateTime? expiry) =>
      expiry == null ||
      DateTime.now().isAfter(expiry.subtract(const Duration(minutes: 1)));

  /// The bearer token for the next request, refreshing it first when it
  /// is missing or about to expire.
  Future<String> _accessToken() async {
    if (isSignedIn) {
      if (_userToken == null || _isExpired(_userTokenExpiry)) {
        await _exchangeSessionToken();
      }
      return _userToken!;
    }
    if (_anonymousToken == null || _isExpired(_anonymousExpiry)) {
      await _fetchAnonymousToken();
    }
    return _anonymousToken!;
  }

  /// Installed-client grant, as the official Android app does it. Returns
  /// an application-only token; no user login involved.
  Future<void> _fetchAnonymousToken() async {
    final response = await inner.post(
      redditTokenEndpoint,
      headers: {
        'Authorization':
            'Basic ${base64Encode(utf8.encode('$redditAndroidClientId:'))}',
        ...redditAppHeaders(_deviceId),
      },
      body: {
        'grant_type': 'https://oauth.reddit.com/grants/installed_client',
        'device_id': _deviceId,
      },
    );
    ServerClient.checkResponseSuccess(redditTokenEndpoint, response);

    final json = response.bodyJson;
    _anonymousToken = json['access_token']! as String;
    _anonymousExpiry = DateTime.now().add(
      Duration(seconds: json['expires_in'] as int? ?? 3600),
    );
  }

  /// Exchange the stored session cookie for a user OAuth token.
  Future<void> _exchangeSessionToken() async {
    final (token, expiry) = await redditUserTokenFromSession(
      sessionCookie!,
      deviceId: _deviceId,
    );
    _userToken = token;
    _userTokenExpiry = expiry;
    onUserTokenRefreshed?.call(_userToken!, _userTokenExpiry!);
  }

  /// Forget the cached tokens, forcing a re-fetch on the next request.
  /// Used after a 401 so a stale token is never retried.
  void _invalidateTokens() {
    _anonymousToken = null;
    _anonymousExpiry = null;
    _userToken = null;
    _userTokenExpiry = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final token = await _accessToken();
    _applyAuth(request, token);

    var response = await inner.send(request);

    // A 401 means the token died (or the session cookie did). Refresh
    // once and retry; if it still fails, the error surfaces as usual.
    // Only plain requests can be retried (their body is re-readable).
    if (response.statusCode == 401 && request is http.Request) {
      await response.stream.drain<void>();
      _invalidateTokens();
      final retryToken = await _accessToken();
      final retry = _cloneRequest(request);
      _applyAuth(retry, retryToken);
      response = await inner.send(retry);
    }

    return response;
  }

  void _applyAuth(http.BaseRequest request, String token) {
    request.headers['Authorization'] = 'Bearer $token';
    final appHeaders = redditAppHeaders(_deviceId);
    for (final entry in appHeaders.entries) {
      request.headers[entry.key] = entry.value;
    }
  }

  http.Request _cloneRequest(http.Request request) {
    final clone = http.Request(request.method, request.url)
      ..bodyBytes = request.bodyBytes
      ..encoding = request.encoding
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection;
    clone.headers.addAll(request.headers);
    return clone;
  }
}

/// Exchange a WebView session cookie for a user OAuth token. Returns
/// the token and its expiry. The session cookie is the long-lived
/// credential; the token is short-lived and is refreshed by calling this
/// again with the same cookie.
///
/// Note: Reddit blocks this request from the app's own network stack
/// (HTTP 403, its bot-protection page), so sign-in runs the exchange
/// inside the WebView instead (see [redditExchangeSessionInWebView]).
/// This Dart version is kept as a fallback and for token refresh.
Future<(String, DateTime)> redditUserTokenFromSession(
  String sessionCookie, {
  String? deviceId,
}) async {
  final id = deviceId ?? redditRandomDeviceId();
  final response = await appHttpClient.post(
    redditSessionTokenEndpoint,
    headers: {
      'Cookie': sessionCookie,
      // The exchange is authenticated as the Android app itself: HTTP
      // Basic auth as the app's client ID. Without it Reddit answers
      // 400 {"params":{"client":"INVALID"}}.
      'Authorization':
          'Basic ${base64Encode(utf8.encode('$redditAndroidClientId:'))}',
      'Content-Type': 'application/json; charset=UTF-8',
      ...redditAppHeaders(id),
    },
    body: jsonEncode({'scopes': redditSessionScopes}),
  );
  ServerClient.checkResponseSuccess(redditSessionTokenEndpoint, response);

  final json = response.bodyJson;
  final token = json['access_token']! as String;
  final expiry = DateTime.now().add(
    Duration(seconds: json['expires_in'] as int? ?? 3600),
  );
  return (token, expiry);
}

/// Exchange the sign-in WebView's session for a user token by running
/// the request as JavaScript inside the WebView.
///
/// Reddit blocks the same request from the app's own network stack
/// (HTTP 403, its bot-protection page), but the WebView is a real
/// browser, so its requests are accepted. The session cookie is sent
/// automatically because the fetch is same-origin. Returns the token
/// and its expiry.
Future<(String, DateTime)> redditExchangeSessionInWebView(
  WebViewController controller,
) async {
  final deviceId = redditRandomDeviceId();
  final basic = base64Encode(utf8.encode('$redditAndroidClientId:'));
  final scopesJson = jsonEncode(redditSessionScopes);
  final js = '''
(async () => {
  try {
    const r = await fetch('https://www.reddit.com/auth/v2/oauth/access-token/session', {
      method: 'POST',
      headers: {
        'Authorization': 'Basic $basic',
        'Content-Type': 'application/json; charset=UTF-8',
        'X-Reddit-Device-Id': '$deviceId',
        'client-vendor-id': '$deviceId',
        'X-Reddit-Retry': 'attempt=0, max=3',
        'X-Reddit-Compression': '1',
        'X-Reddit-QoS': 'down-rate-mbps=12.500',
        'X-Reddit-Media-Codecs': 'available-codecs=video/avc, video/hevc',
        'Device-Name': 'Google;Pixel 9 Pro',
        'X-Reddit-Http-QoS': 'GOOD',
        'Accept-Language': 'en-US',
      },
      body: JSON.stringify({scopes: $scopesJson}),
      credentials: 'include',
    });
    const text = await r.text();
    return JSON.stringify({status: r.status, body: text});
  } catch (e) {
    return JSON.stringify({status: 0, body: String(e)});
  }
})()
''';
  final result = await controller.runJavaScriptReturningResult(js);
  final outer = jsonDecode(result.toString()) as Map<String, dynamic>;
  final status = outer['status'] as int;
  final body = outer['body'] as String;
  if (status != 200) {
    throw Exception('Reddit session exchange failed: HTTP $status: $body');
  }
  final data = jsonDecode(body) as Map<String, dynamic>;
  final token = data['access_token'] as String;
  final expiry = DateTime.now().add(
    Duration(seconds: data['expires_in'] as int? ?? 3600),
  );
  return (token, expiry);
}

/// Read the session cookie for `reddit.com` out of the sign-in WebView.
///
/// Implemented natively (Android `CookieManager`), because the WebView's
/// `reddit_session` cookie is HttpOnly and JavaScript cannot read it.
/// Returns the raw cookie string (`name=value; name=value; ...`), or an
/// empty string when nothing is stored. See `MainActivity.kt`.
Future<String> redditReadWebViewCookies() async {
  final cookies =
      await redditCookieChannel.invokeMethod<String>('getCookies');
  return cookies ?? '';
}

/// The platform channel the native cookie reader listens on.
const redditCookieChannel = MethodChannel('dev.deltazsk.interstellar/reddit');
