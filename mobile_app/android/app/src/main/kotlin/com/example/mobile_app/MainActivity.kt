package com.example.mobile_app

import android.app.Activity
import android.app.DownloadManager
import android.app.AlertDialog
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.util.Log
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    private val updaterChannel = "deng_link/apk_updater"
    private val chatPrivacyChannel = "deng_link/chat_privacy"
    private var isChatScreenActive = false
    private var screenCaptureCallbackRegistered = false
    private val screenshotCallback = Activity.ScreenCaptureCallback {
        if (isChatScreenActive) {
            runOnUiThread {
                AlertDialog.Builder(this)
                    .setTitle("Privacy Notice")
                    .setMessage(
                        "Users on Deng Link are protected according to Deng Link policy on privacy and security.",
                    )
                    .setPositiveButton("OK", null)
                    .show()
            }
        }
    }

    override fun onStart() {
        super.onStart()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
            !screenCaptureCallbackRegistered
        ) {
            try {
                registerScreenCaptureCallback(mainExecutor, screenshotCallback)
                screenCaptureCallbackRegistered = true
            } catch (error: SecurityException) {
                Log.w("DengLink", "Screenshot detection is unavailable.", error)
            }
        }
    }

    override fun onStop() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
            screenCaptureCallbackRegistered
        ) {
            try {
                unregisterScreenCaptureCallback(screenshotCallback)
            } catch (error: SecurityException) {
                Log.w("DengLink", "Could not unregister screenshot detection.", error)
            } finally {
                screenCaptureCallbackRegistered = false
            }
        }
        super.onStop()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, updaterChannel)
            .setMethodCallHandler { call, result ->
                if (call.method != "downloadAndInstall") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val url = call.argument<String>("url")
                if (url == null || !url.startsWith("https://")) {
                    result.error("invalid_url", "A valid HTTPS APK URL is required.", null)
                    return@setMethodCallHandler
                }
                downloadAndInstall(url, result)
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, chatPrivacyChannel)
            .setMethodCallHandler { call, result ->
                if (call.method != "setEnabled") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val enabled = call.arguments as? Boolean
                if (enabled == null) {
                    result.error("invalid_argument", "Expected a Boolean value.", null)
                    return@setMethodCallHandler
                }
                if (enabled) {
                    isChatScreenActive = true
                    window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                } else {
                    isChatScreenActive = false
                    window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                }
                result.success(null)
            }
    }

    private fun downloadAndInstall(url: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            startActivity(
                Intent(
                    android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName"),
                ),
            )
            result.error(
                "install_permission_required",
                "Allow Deng Link to install updates, then check again.",
                null,
            )
            return
        }

        val manager = getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
        val request = DownloadManager.Request(Uri.parse(url))
            .setTitle("Deng Link update")
            .setDescription("Downloading the latest Deng Link release")
            .setMimeType("application/vnd.android.package-archive")
            .setNotificationVisibility(
                DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED,
            )
            .setAllowedOverMetered(true)
            .setAllowedOverRoaming(false)
        val downloadId = manager.enqueue(request)
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (intent.getLongExtra(DownloadManager.EXTRA_DOWNLOAD_ID, -1) != downloadId) {
                    return
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    unregisterReceiver(this)
                } else {
                    unregisterReceiver(this)
                }
                val query = DownloadManager.Query().setFilterById(downloadId)
                manager.query(query).use { cursor ->
                    if (!cursor.moveToFirst()) return
                    val statusColumn = cursor.getColumnIndex(DownloadManager.COLUMN_STATUS)
                    if (statusColumn < 0 ||
                        cursor.getInt(statusColumn) != DownloadManager.STATUS_SUCCESSFUL
                    ) {
                        return
                    }
                }
                val apkUri = manager.getUriForDownloadedFile(downloadId) ?: return
                val installIntent = Intent(Intent.ACTION_VIEW)
                    .setDataAndType(apkUri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                startActivity(installIntent)
            }
        }
        val filter = IntentFilter(DownloadManager.ACTION_DOWNLOAD_COMPLETE)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(receiver, filter)
        }
        result.success(downloadId)
    }
}
