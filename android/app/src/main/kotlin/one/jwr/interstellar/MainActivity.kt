package one.jwr.interstellar

import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response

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
                // Exchange the session cookie for a user OAuth token
                // through OkHttp, the official Reddit app's network
                // stack. Reddit's bot protection blocks the same
                // request from the app's Dart HTTP stack and from the
                // WebView, but OkHttp's TLS fingerprint is the one the
                // real app uses, so it is accepted. Expects `headers`
                // (a map of header name to value, including Cookie and
                // Authorization) and `body` (the JSON request body).
                // Answers with a map of `status` (int) and `body`.
                "exchangeSession" -> {
                    val headers =
                        call.argument<Map<String, String>>("headers")
                            ?: emptyMap()
                    val body = call.argument<String>("body") ?: ""
                    val requestBody = body.toRequestBody(
                        "application/json; charset=UTF-8".toMediaType(),
                    )
                    val requestBuilder = Request.Builder()
                        .url(
                            "https://www.reddit.com/auth/v2/oauth/access-token/session",
                        )
                        .post(requestBody)
                    for ((name, value) in headers) {
                        requestBuilder.header(name, value)
                    }
                    val mainHandler = Handler(Looper.getMainLooper())
                    OkHttpClient().newCall(requestBuilder.build()).enqueue(
                        object : Callback {
                            override fun onFailure(call: Call, e: IOException) {
                                mainHandler.post {
                                    result.error(
                                        "NETWORK_ERROR",
                                        e.message,
                                        null,
                                    )
                                }
                            }

                            override fun onResponse(
                                call: Call,
                                response: Response,
                            ) {
                                val responseBody =
                                    response.body?.string() ?: ""
                                val status = response.code
                                response.close()
                                mainHandler.post {
                                    result.success(
                                        mapOf(
                                            "status" to status,
                                            "body" to responseBody,
                                        ),
                                    )
                                }
                            }
                        },
                    )
                }
                else -> result.notImplemented()
            }
        }
    }
}
