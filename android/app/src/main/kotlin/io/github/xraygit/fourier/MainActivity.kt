package io.github.xraygit.fourier

import android.Manifest
import android.content.pm.PackageManager
import android.content.ContentProviderClient
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.core.app.NotificationCompat
import androidx.core.content.FileProvider
import android.app.NotificationChannel
import android.app.NotificationManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val MOVE_CHANNEL = "io.github.xraygit.fourier/move_to_background"
    private val BADGE_CHANNEL = "io.github.xraygit.fourier/badge"
    private val AUTH_CALLBACK_CHANNEL = "io.github.xraygit.fourier/auth_callback"
    private val APP_UPDATE_CHANNEL = "io.github.xraygit.fourier/app_update"
    private val BADGE_NOTIFICATION_ID = 1001
    private val BADGE_CHANNEL_ID = "badge_channel"
    private var authCallbackChannel: MethodChannel? = null
    private var pendingAuthCallback: String? = null

    // Auth callbacks are consumed by AUTH_CALLBACK_CHANNEL. Letting Flutter's
    // default deep-link handler see the same URI would push a second route over
    // the waiting dialog, so the dialog's completion would pop the wrong route.
    override fun shouldHandleDeeplinking(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // 退到后台
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MOVE_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "moveTaskToBack") {
                val moved = moveTaskToBack(true)
                result.success(moved)
            } else {
                result.notImplemented()
            }
        }

        // 桌面角标
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BADGE_CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "updateBadge") {
                val count = call.argument<Int>("count") ?: 0
                setBadge(count)
                result.success(null)
            } else if (call.method == "removeBadge") {
                setBadge(0)
                result.success(null)
            } else {
                result.notImplemented()
            }
        }

        authCallbackChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            AUTH_CALLBACK_CHANNEL
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "takePendingAuthCallback" -> {
                        val callback = pendingAuthCallback
                        pendingAuthCallback = null
                        result.success(callback)
                    }
                    "clearPendingAuthCallback" -> {
                        pendingAuthCallback = null
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        captureAuthCallback(intent)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            APP_UPDATE_CHANNEL
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "installAndroidApk" -> {
                    val path = call.arguments as? String
                    if (path == null) {
                        result.error("INVALID_ARGUMENT", "Expected APK path", null)
                    } else {
                        installAndroidApk(path, result)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureAuthCallback(intent)
    }

    private fun captureAuthCallback(intent: Intent?) {
        val uri = intent?.data ?: return
        if (uri.scheme != "folo" || uri.host != "fourier-auth") return

        val callback = uri.toString()
        pendingAuthCallback = callback
        authCallbackChannel?.invokeMethod(
            "onAuthCallback",
            callback,
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    if (result == true && pendingAuthCallback == callback) {
                        pendingAuthCallback = null
                    }
                }

                override fun error(code: String, message: String?, details: Any?) = Unit

                override fun notImplemented() = Unit
            }
        )
    }

    private fun setBadge(count: Int) {
        if (tryVivoBadge(count)) return
        fallbackNotificationBadge(count)
    }

    private fun installAndroidApk(path: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            try {
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:$packageName")
                    )
                )
                result.success(false)
            } catch (error: Exception) {
                result.error("INSTALL_PERMISSION_UNAVAILABLE", error.message, null)
            }
            return
        }

        val apk = java.io.File(path)
        if (!apk.isFile) {
            result.error("APK_NOT_FOUND", "Downloaded APK does not exist", null)
            return
        }
        val uri = FileProvider.getUriForFile(
            this,
            "$packageName.update-files",
            apk
        )
        val intent = Intent(Intent.ACTION_INSTALL_PACKAGE).apply {
            data = uri
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            putExtra(Intent.EXTRA_NOT_UNKNOWN_SOURCE, true)
            putExtra(Intent.EXTRA_RETURN_RESULT, false)
        }
        try {
            startActivity(intent)
            result.success(true)
        } catch (error: Exception) {
            result.error("INSTALLER_UNAVAILABLE", error.message, null)
        }
    }

    /** Vivo / Origin OS ContentProvider 直写角标，不需要通知 */
    private fun tryVivoBadge(count: Int): Boolean {
        return try {
            val uri = Uri.parse("content://com.vivo.abe.provider.launcher.notification.num")
            var client: ContentProviderClient? = null
            try {
                client = contentResolver.acquireUnstableContentProviderClient(uri)
                if (client != null) {
                    val extra = Bundle().apply {
                        putString("package", packageName)
                        putString("class", this@MainActivity.componentName.className)
                        putInt("badgenumber", count)
                    }
                    val result = client.call("change_badge", null, extra)
                    result?.getInt("result") == 0
                } else false
            } finally {
                client?.close()
            }
        } catch (_: Exception) {
            false
        }
    }

    /** 通用兜底：发静默通知驱动角标 */
    private fun fallbackNotificationBadge(count: Int) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (count <= 0) {
            nm.cancel(BADGE_NOTIFICATION_ID)
            return
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) return

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                BADGE_CHANNEL_ID, "桌面角标", NotificationManager.IMPORTANCE_MIN
            ).apply {
                setShowBadge(true)
            }
            nm.createNotificationChannel(channel)
        }

        val notification = NotificationCompat.Builder(this, BADGE_CHANNEL_ID)
            .setContentTitle("未读文章")
            .setContentText("$count 篇未读")
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setSilent(true)
            .setOngoing(true)
            .setNumber(count)
            .build()

        nm.notify(BADGE_NOTIFICATION_ID, notification)
    }
}
