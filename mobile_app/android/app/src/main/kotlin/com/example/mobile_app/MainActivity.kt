package com.example.mobile_app

import android.Manifest
import android.app.DownloadManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    private val updaterChannel = "deng_link/apk_updater"
    private val chatPrivacyChannel = "deng_link/chat_privacy"
    private val webPermissionsChannel = "deng_link/webview_permissions"
    private val mediaPermissionRequestCode = 7412
    private var pendingMediaPermissionResult: MethodChannel.Result? = null
    private var pendingMediaPermissions: List<String> = emptyList()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, updaterChannel)
            .setMethodCallHandler { call, result ->
                if (call.method == "getDownloadProgress") {
                    val downloadId = call.argument<Number>("downloadId")?.toLong()
                    if (downloadId == null) {
                        result.error("invalid_download_id", "A download ID is required.", null)
                        return@setMethodCallHandler
                    }
                    val manager = getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
                    manager.query(DownloadManager.Query().setFilterById(downloadId)).use { cursor ->
                        if (!cursor.moveToFirst()) {
                            result.error("download_not_found", "The update download was not found.", null)
                            return@setMethodCallHandler
                        }
                        result.success(
                            mapOf(
                                "status" to cursor.getInt(
                                    cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS),
                                ),
                                "bytesDownloaded" to cursor.getLong(
                                    cursor.getColumnIndexOrThrow(
                                        DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR,
                                    ),
                                ),
                                "totalBytes" to cursor.getLong(
                                    cursor.getColumnIndexOrThrow(
                                        DownloadManager.COLUMN_TOTAL_SIZE_BYTES,
                                    ),
                                ),
                            ),
                        )
                    }
                    return@setMethodCallHandler
                }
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
                when (call.method) {
                    "enable" -> {
                        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        result.success(null)
                    }
                    "disable" -> {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, webPermissionsChannel)
            .setMethodCallHandler { call, result ->
                if (call.method != "requestMediaPermissions") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                if (pendingMediaPermissionResult != null) {
                    result.error(
                        "permission_request_in_progress",
                        "A media permission request is already in progress.",
                        null,
                    )
                    return@setMethodCallHandler
                }
                val permissions = mutableListOf<String>()
                if (call.argument<Boolean>("camera") == true) {
                    permissions.add(Manifest.permission.CAMERA)
                }
                if (call.argument<Boolean>("microphone") == true) {
                    permissions.add(Manifest.permission.RECORD_AUDIO)
                }
                if (permissions.isEmpty()) {
                    result.error(
                        "missing_media_permission",
                        "A camera or microphone permission is required.",
                        null,
                    )
                    return@setMethodCallHandler
                }
                val missingPermissions = permissions.filter {
                    checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
                }
                if (missingPermissions.isEmpty()) {
                    result.success(true)
                } else {
                    pendingMediaPermissions = permissions
                    pendingMediaPermissionResult = result
                    requestPermissions(
                        missingPermissions.toTypedArray(),
                        mediaPermissionRequestCode,
                    )
                }
            }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (requestCode == mediaPermissionRequestCode) {
            val granted = pendingMediaPermissions.all {
                checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
            }
            pendingMediaPermissionResult?.success(granted)
            pendingMediaPermissionResult = null
            pendingMediaPermissions = emptyList()
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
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
                unregisterReceiver(this)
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
