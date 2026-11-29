package one.jwr.interstellar

import android.webkit.CookieManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.deltazsk.interstellar/reddit",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                // Reddit's session cookie is HttpOnly, so JavaScript in
                // the sign-in WebView cannot read it. The native
                // CookieManager shares the WebView's cookie store, so it
                // can. Used to read the session cookie after a Reddit
                // sign-in, so it can be exchanged for a user OAuth token.
                "getCookies" -> {
                    val cookies =
                        CookieManager.getInstance()
                            .getCookie("https://www.reddit.com") ?: ""
                    result.success(cookies)
                }
                else -> result.notImplemented()
            }
        }
    }
}
