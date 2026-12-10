package io.github.gurara_nya.agents

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.widget.Toast
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.security.MessageDigest

/** One private directory for both the downloader and the read-only installer grant. */
internal class ApkUpdater(private val activity: Activity) {
    val directory: File get() = File(activity.cacheDir, "updates").canonicalFile
    private data class Request(val path: String, val digest: String)
    private class Failure(val code: String, override val message: String) : Exception(message)
    private var awaiting: Request? = null
    private var verifying = false
    val awaitingPermission get() = awaiting != null

    fun restore(state: Bundle?) {
        val path = state?.getString("update.path") ?: return
        val digest = state.getString("update.sha256") ?: return
        awaiting = Request(path, digest)
    }

    fun save(state: Bundle) {
        awaiting?.let {
            state.putString("update.path", it.path)
            state.putString("update.sha256", it.digest)
        }
    }

    fun install(path: String, digest: String, result: MethodChannel.Result) {
        if (verifying || awaitingPermission) {
            result.error("install_busy", "正在等待系统处理安装请求", null)
            return
        }
        verifyAndOpen(Request(path, digest), result)
    }

    private fun allowed(): Boolean = Build.VERSION.SDK_INT < 26 || activity.packageManager.canRequestPackageInstalls()

    fun onPermissionResult() {
        val request = awaiting ?: return
        awaiting = null
        // OEM settings screens can return RESULT_CANCELED even when permission was granted.
        if (allowed()) verifyAndOpen(request, null)
        else report(null, Failure("permission_denied", "尚未允许 Agents 安装未知应用。要继续，请再点一次「安装」。"))
    }

    private fun verifyAndOpen(request: Request, result: MethodChannel.Result?) {
        verifying = true
        Thread {
            val verified = runCatching { verify(request) }
            activity.runOnUiThread {
                verifying = false
                if (activity.isFinishing || activity.isDestroyed) return@runOnUiThread
                try {
                    val apk = verified.getOrThrow()
                    if (!allowed()) {
                        if (result == null) throw Failure("permission_denied", "系统未允许 Agents 安装未知应用，请重新授权")
                        awaiting = request
                        try {
                            @Suppress("DEPRECATION")
                            activity.startActivityForResult(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:${activity.packageName}")), REQUEST_INSTALL_PERMISSION)
                        } catch (e: ActivityNotFoundException) {
                            throw Failure("no_settings", "系统没有提供授权页面，请在系统设置中允许 Agents 安装未知应用")
                        }
                        result.success("settings")
                    } else {
                        openInstaller(apk)
                        result?.success("installing")
                    }
                } catch (e: Exception) {
                    awaiting = null
                    report(result, when (e) {
                        is Failure -> e
                        is SecurityException -> Failure("install_blocked", "系统安全策略阻止了安装，请检查设备的安装限制")
                        is IOException -> Failure("missing_apk", "安装包无法读取，请重新下载")
                        else -> Failure("install_failed", "打开安装程序失败：${e.message ?: e.javaClass.simpleName}")
                    })
                }
            }
        }.start()
    }

    private fun report(result: MethodChannel.Result?, failure: Failure) {
        if (result != null) result.error(failure.code, failure.message, null)
        else Toast.makeText(activity, failure.message, Toast.LENGTH_LONG).show()
    }

    @Suppress("DEPRECATION")
    private fun verify(request: Request): File {
        val apk = File(request.path).canonicalFile
        if (apk.parentFile != directory || !apk.extension.equals("apk", ignoreCase = true)) {
            throw Failure("invalid_path", "安装包不在 Agents 更新目录中，请重新下载")
        }
        if (!apk.isFile) throw Failure("missing_apk", "已下载的安装包已被清理，请重新下载")
        val hash = MessageDigest.getInstance("SHA-256")
        apk.inputStream().buffered().use { stream ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val n = stream.read(buffer)
                if (n == -1) break
                hash.update(buffer, 0, n)
            }
        }
        val actual = hash.digest().joinToString("") { "%02x".format(it) }
        if (!actual.equals(request.digest, ignoreCase = true)) {
            throw Failure("invalid_digest", "安装包 SHA-256 校验失败，请重新下载")
        }
        val pm = activity.packageManager
        val flags = if (Build.VERSION.SDK_INT >= 28) PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES
        val archive = pm.getPackageArchiveInfo(apk.path, flags) ?: throw Failure("invalid_apk", "系统无法识别这个 APK 安装包")
        if (archive.packageName != activity.packageName) throw Failure("package_mismatch", "这个安装包不属于当前 Agents 应用")
        val current = pm.getPackageInfo(activity.packageName, flags)
        if (!sameSigner(current, archive)) throw Failure("signature_mismatch", "安装包的签名与当前 Agents 应用不匹配")
        return apk
    }

    @Suppress("DEPRECATION")
    private fun sameSigner(current: PackageInfo, archive: PackageInfo): Boolean {
        if (Build.VERSION.SDK_INT < 28) {
            val installed = current.signatures?.toSet().orEmpty()
            return installed.isNotEmpty() && installed == archive.signatures?.toSet()
        }
        val old = current.signingInfo ?: return false
        val next = archive.signingInfo ?: return false
        val installed = old.apkContentsSigners.toSet()
        if (installed.isEmpty()) return false
        if (installed == next.apkContentsSigners.toSet()) return true
        // Android permits a single signer to delegate future updates through a signed lineage.
        return installed.size == 1 && !next.hasMultipleSigners() &&
            next.signingCertificateHistory?.contains(installed.single()) == true
    }

    @Suppress("DEPRECATION")
    private fun openInstaller(apk: File) {
        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.updates", apk)
        val flags = PackageManager.MATCH_DEFAULT_ONLY or PackageManager.MATCH_SYSTEM_ONLY
        var denied: SecurityException? = null
        for (action in listOf(Intent.ACTION_INSTALL_PACKAGE, Intent.ACTION_VIEW)) {
            val intent = Intent(action).setDataAndType(uri, APK_MIME).apply {
                clipData = ClipData.newRawUri("Agents APK", uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            for (handler in activity.packageManager.queryIntentActivities(intent, flags)) {
                val info = handler.activityInfo
                if (!info.exported) continue
                intent.component = ComponentName(info.packageName, info.name)
                try {
                    activity.startActivity(intent)
                    return
                } catch (e: ActivityNotFoundException) {
                    // Handler was disabled between resolution and launch. Try the next one.
                } catch (e: SecurityException) {
                    // Some OEMs export a privileged installer as well as the user-facing one.
                    denied = e
                }
            }
        }
        if (denied != null) throw denied
        throw Failure("no_installer", "未找到可用的系统安装程序，请在系统设置中启用软件包安装程序")
    }

    companion object {
        const val REQUEST_INSTALL_PERMISSION = 4104
        private const val APK_MIME = "application/vnd.android.package-archive"
    }
}
