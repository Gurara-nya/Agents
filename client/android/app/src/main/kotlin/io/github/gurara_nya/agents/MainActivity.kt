package io.github.gurara_nya.agents

import android.Manifest
import android.app.Activity
import android.app.PictureInPictureParams
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Rational
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * 与 Windows 版共用的原生通道 `agents/window`，Android 上实现手机需要的几项：
 * - 设备令牌：用 Android Keystore 里的 AES-GCM 密钥加密后存进本应用私有的 SharedPreferences；
 * - 用系统浏览器打开回复里的网页链接（只接受 http / https）；
 * - 用系统文件选择器选附件，复制到本应用缓存目录后把路径交给 Flutter（每个文件最多读 25 MB + 1 字节）；
 * - 系统通知（见 AgentNotifications）、后台保持连接的前台服务（ConnectionService）、画中画悬浮窗。
 * 其余只在桌面端有意义的方法（托盘、窗口标题栏等）返回 notImplemented，Dart 侧已按平台跳过。
 */
class MainActivity : FlutterActivity() {
    private var pendingPick: MethodChannel.Result? = null
    private var pendingSave: Pair<ByteArray, MethodChannel.Result>? = null
    private var pendingPermission: MethodChannel.Result? = null
    private var channel: MethodChannel? = null

    /** 被点通知启动时的那条通知，等 Dart 准备好以后取走（只取一次）。 */
    private var launchPayload: Map<String, Any?>? = null

    private var keepAliveWanted = false
    private var keepAliveText = ""
    private var pipWanted = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 上次选附件留下的临时副本，启动时清掉。
        File(cacheDir, PICKED_DIR).deleteRecursively()
        AgentNotifications.ensureChannels(this)
        if (savedInstanceState == null) launchPayload = payloadOf(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val payload = payloadOf(intent) ?: return
        val ch = channel
        if (ch != null) ch.invokeMethod("notificationTap", payload) else launchPayload = payload
    }

    /** 离开前台（切到后台、进入画中画、锁屏）：需要时启动前台服务，保持与主机的连接。 */
    override fun onPause() {
        super.onPause()
        // 应用自己打开的系统界面（选文件、另存为、权限对话框）不算离开应用，不必启动后台连接。
        val ownUi = pendingPick != null || pendingSave != null || pendingPermission != null
        if (keepAliveWanted && !ownUi && !ConnectionService.requested && !isChangingConfigurations) {
            ConnectionService.start(this, keepAliveText)
        }
    }

    override fun onResume() {
        super.onResume()
        if (ConnectionService.requested) ConnectionService.stop(this)
    }

    /** 安卓 8–11 没有“自动进入画中画”，在用户离开应用时手动进入。 */
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        if (pipWanted && Build.VERSION.SDK_INT in 26..30) enterPip()
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        channel?.invokeMethod("pipChanged", isInPictureInPictureMode)
    }

    override fun onDestroy() {
        if (!isChangingConfigurations) ConnectionService.stop(this)
        super.onDestroy()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        if (Bridge.channel === channel) Bridge.channel = null
        channel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun payloadOf(intent: Intent?): Map<String, Any?>? {
        val tag = intent?.getStringExtra(AgentNotifications.EXTRA_TAG) ?: return null
        return mapOf(
            "tag" to tag,
            "roomId" to intent.getStringExtra(AgentNotifications.EXTRA_ROOM),
            "kind" to intent.getStringExtra(AgentNotifications.EXTRA_KIND),
            "targetId" to intent.getStringExtra(AgentNotifications.EXTRA_TARGET),
        )
    }

    private fun pipSupported(): Boolean =
        Build.VERSION.SDK_INT >= 26 && packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

    private fun pipParams(): PictureInPictureParams? {
        if (Build.VERSION.SDK_INT < 26) return null
        val builder = PictureInPictureParams.Builder().setAspectRatio(Rational(4, 3))
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setAutoEnterEnabled(pipWanted)
            builder.setSeamlessResizeEnabled(false)
        }
        return builder.build()
    }

    private fun applyPipParams() {
        if (!pipSupported()) return
        val params = pipParams() ?: return
        try {
            setPictureInPictureParams(params)
        } catch (e: Exception) {
            // 某些设备 / 分屏状态下不允许设置，忽略。
        }
    }

    private fun enterPip(): Boolean {
        if (!pipSupported()) return false
        val params = pipParams() ?: return false
        return try {
            enterPictureInPictureMode(params)
        } catch (e: Exception) {
            false
        }
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33 ||
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(AgentNotifications.allowed(this))
            return
        }
        if (pendingPermission != null) {
            result.error("busy", "正在请求通知权限", null)
            return
        }
        pendingPermission = result
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_NOTIFICATIONS)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_NOTIFICATIONS) return
        pendingPermission?.success(AgentNotifications.allowed(this))
        pendingPermission = null
    }

    /** 用户拒绝过两次后系统不再弹窗：打开本应用的通知设置页。 */
    private fun openNotificationSettings(): Boolean = try {
        val intent = if (Build.VERSION.SDK_INT >= 26) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
        }
        startActivity(intent)
        true
    } catch (e: ActivityNotFoundException) {
        false
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "agents/window")
        channel = ch
        Bridge.channel = ch
        ch.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "notificationsAllowed" -> result.success(AgentNotifications.allowed(this))
                    "requestNotificationPermission" -> requestNotificationPermission(result)
                    "openNotificationSettings" -> result.success(openNotificationSettings())
                    "showNotification" -> {
                        (call.arguments as? Map<*, *>)?.let { AgentNotifications.post(this, it) }
                        result.success(null)
                    }
                    "cancelNotification" -> {
                        AgentNotifications.cancel(this, call.argument<String>("tag").orEmpty())
                        result.success(null)
                    }
                    "cancelAllNotifications" -> {
                        AgentNotifications.cancelAll(this)
                        result.success(null)
                    }
                    "setKeepAlive" -> {
                        keepAliveWanted = call.argument<Boolean>("enabled") == true
                        keepAliveText = call.argument<String>("text").orEmpty()
                        if (keepAliveWanted) ConnectionService.update(this, keepAliveText) else ConnectionService.stop(this)
                        result.success(null)
                    }
                    "setPip" -> {
                        pipWanted = call.argument<Boolean>("enabled") == true
                        applyPipParams()
                        result.success(null)
                    }
                    "enterPip" -> result.success(enterPip())
                    "takeLaunchNotification" -> {
                        result.success(launchPayload)
                        launchPayload = null
                    }
                    "loadDeviceToken" -> result.success(DeviceTokens.load(this, call.argument<String>("host").orEmpty()))
                    "saveDeviceToken" -> {
                        DeviceTokens.save(this, call.argument<String>("host").orEmpty(), call.argument<String>("token").orEmpty())
                        result.success(null)
                    }
                    "forgetDeviceToken" -> {
                        DeviceTokens.forget(this, call.argument<String>("host").orEmpty())
                        result.success(null)
                    }
                    "openUrl" -> result.success(openUrl(call.argument<String>("url").orEmpty()))
                    "installApk" -> result.success(installApk(call.argument<String>("path").orEmpty()))
                    "pickFiles" -> pickFiles(result)
                    "saveBytes" -> saveBytes(
                        call.argument<String>("filename").orEmpty(),
                        call.argument<ByteArray>("bytes") ?: ByteArray(0),
                        result,
                    )
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("native_error", e.message ?: e.javaClass.simpleName, null)
            }
        }
    }

    /**
     * 「检查更新」下载好的新版 APK：交给系统安装程序。还没允许“安装来自本应用的应用”时先打开那个设置页，
     * 返回 "settings"；已交给安装程序返回 "installing"。只接受缓存目录 updates/ 里的文件。
     */
    private fun installApk(path: String): String {
        val updates = File(cacheDir, "updates").canonicalFile
        val apk = File(path).canonicalFile
        if (apk.parentFile != updates || !apk.isFile || !apk.name.endsWith(".apk")) return "invalid"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
            startActivity(
                Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName"))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            return "settings"
        }
        val uri = androidx.core.content.FileProvider.getUriForFile(this, "$packageName.updates", apk)
        val intent = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            startActivity(intent)
            "installing"
        } catch (e: ActivityNotFoundException) {
            "invalid"
        }
    }

    private fun openUrl(url: String): Boolean {
        val uri = Uri.parse(url)
        if (uri.scheme != "http" && uri.scheme != "https") return false
        return try {
            startActivity(Intent(Intent.ACTION_VIEW, uri))
            true
        } catch (e: ActivityNotFoundException) {
            false
        }
    }

    private fun pickFiles(result: MethodChannel.Result) {
        if (pendingPick != null) {
            result.error("busy", "文件选择器已经打开", null)
            return
        }
        pendingPick = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, PICK_FILES)
        } catch (e: ActivityNotFoundException) {
            pendingPick = null
            result.error("no_picker", "这台设备没有文件选择器", null)
        }
    }

    /** 系统“另存为”：用户选好位置后把内容写进去，返回文件名；取消时返回 null。 */
    private fun saveBytes(name: String, bytes: ByteArray, result: MethodChannel.Result) {
        if (pendingSave != null) {
            result.error("busy", "另存为对话框已经打开", null)
            return
        }
        pendingSave = bytes to result
        val ext = name.substringAfterLast('.', "").lowercase()
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mime
            putExtra(Intent.EXTRA_TITLE, name.ifBlank { "file" })
        }
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, SAVE_FILE)
        } catch (e: ActivityNotFoundException) {
            pendingSave = null
            result.error("no_picker", "这台设备不支持另存为", null)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == SAVE_FILE) {
            val (bytes, result) = pendingSave ?: return
            pendingSave = null
            val uri = data?.data
            if (resultCode != Activity.RESULT_OK || uri == null) {
                result.success(null)
                return
            }
            Thread {
                try {
                    contentResolver.openOutputStream(uri)?.use { it.write(bytes) } ?: throw IllegalStateException("无法写入")
                    val shown = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                        if (c.moveToFirst()) c.getString(0) else null
                    } ?: uri.lastPathSegment
                    runOnUiThread { result.success(shown) }
                } catch (e: Exception) {
                    runOnUiThread { result.error("save_failed", e.message ?: "保存失败", null) }
                }
            }.start()
            return
        }
        if (requestCode != PICK_FILES) return
        val result = pendingPick ?: return
        pendingPick = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(emptyList<String>())
            return
        }
        val uris = buildList {
            val clip = data.clipData
            if (clip != null) {
                for (i in 0 until clip.itemCount) add(clip.getItemAt(i).uri)
            } else {
                data.data?.let { add(it) }
            }
        }
        Thread {
            val paths = uris.take(MAX_FILES).mapNotNull { copyToCache(it) }
            runOnUiThread { result.success(paths) }
        }.start()
    }

    private fun copyToCache(uri: Uri): String? = try {
        val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
            if (c.moveToFirst()) c.getString(0) else null
        } ?: "file"
        val safe = name.replace(Regex("[\\\\/:*?\"<>|\\x00-\\x1f]"), "_").take(120).ifBlank { "file" }
        val dir = File(cacheDir, "$PICKED_DIR/${System.nanoTime()}").apply { mkdirs() }
        val out = File(dir, safe)
        contentResolver.openInputStream(uri)?.use { input ->
            out.outputStream().use { output ->
                // 只读到上限多一个字节：超过 25 MB 的文件由 Flutter 侧提示并跳过，不必整份复制。
                val buffer = ByteArray(64 * 1024)
                var total = 0L
                while (total <= MAX_BYTES) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    output.write(buffer, 0, n)
                    total += n
                }
            }
        } ?: throw IllegalStateException("无法读取")
        out.absolutePath
    } catch (e: Exception) {
        null
    }

    private companion object {
        const val PICK_FILES = 4101
        const val SAVE_FILE = 4102
        const val REQUEST_NOTIFICATIONS = 4103
        const val MAX_FILES = 16
        const val MAX_BYTES = 25L * 1024 * 1024
        const val PICKED_DIR = "picked"
    }
}

/** 设备令牌：密钥留在 Android Keystore 里（不可导出），磁盘上只有密文。 */
private object DeviceTokens {
    private const val ALIAS = "agents-device-token"
    private const val PREFS = "agents_device_tokens"
    private const val IV_BYTES = 12

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build()
        )
        return generator.generateKey()
    }

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun save(context: Context, host: String, token: String) {
        if (host.isEmpty() || token.isEmpty()) return
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        val sealed = cipher.iv + cipher.doFinal(token.toByteArray(Charsets.UTF_8))
        prefs(context).edit().putString(host, Base64.encodeToString(sealed, Base64.NO_WRAP)).apply()
    }

    fun load(context: Context, host: String): String? {
        val raw = prefs(context).getString(host, null) ?: return null
        return try {
            val sealed = Base64.decode(raw, Base64.NO_WRAP)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, sealed, 0, IV_BYTES))
            String(cipher.doFinal(sealed, IV_BYTES, sealed.size - IV_BYTES), Charsets.UTF_8)
        } catch (e: Exception) {
            // 密钥丢失（例如恢复出厂、换机）时密文无法解开：丢掉，重新配对即可。
            forget(context, host)
            null
        }
    }

    fun forget(context: Context, host: String) {
        prefs(context).edit().remove(host).apply()
    }
}
