package ua.lutsk.foofloo.foofloo

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

// Must stay an AudioServiceActivity: background audio (just_audio_background)
// needs the engine cached by audio_service.
class MainActivity : AudioServiceActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ua.lutsk.foofloo/updater")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "versionCode" -> result.success(versionCode())
                    "versionName" -> result.success(
                        packageManager.getPackageInfo(packageName, 0).versionName ?: "")
                    "install" -> {
                        val path = call.argument<String>("path")
                        if (path == null) result.error("args", "path missing", null)
                        else result.success(install(File(path)))
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun versionCode(): Long {
        val info = packageManager.getPackageInfo(packageName, 0)
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode
        else @Suppress("DEPRECATION") info.versionCode.toLong()
    }

    /** Returns "started", or "permission" when the user must first allow
     *  installs from this app (the settings screen is opened for them). */
    private fun install(apk: File): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            startActivity(
                Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName"))
            )
            return "permission"
        }
        val uri = FileProvider.getUriForFile(this, "$packageName.updates", apk)
        startActivity(
            Intent(Intent.ACTION_VIEW)
                .setDataAndType(uri, "application/vnd.android.package-archive")
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        )
        return "started"
    }
}
