package com.zek.backup.engine.cli

import android.app.Service
import android.content.Intent
import android.os.IBinder
import com.zek.backup.engine.Engine
import java.io.File
import kotlin.concurrent.thread

/**
 * Runs `install-apks` inside the engine's own installed package, where a
 * `PackageInstaller` session has the context it needs. The CLI starts this
 * service when its direct `app_process` start cannot do the install.
 */
class HeadlessInstallerService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val extras = intent?.extras ?: run {
            stopSelf(startId)
            return START_NOT_STICKY
        }

        val resultFile = extras.getString(EXTRA_RESULT_FILE)?.takeIf { it.isNotBlank() }
        thread(name = "zek-installer") {
            val previousContext = Engine.installContextOverride
            try {
                Engine.installContextOverride = applicationContext
                val args = buildArgs(extras)
                val exitCode = HeadlessMain.run(args)
                writeResult(resultFile, exitCode, null)
            } catch (t: Throwable) {
                writeResult(resultFile, 1, t.message ?: t::class.java.name)
            } finally {
                Engine.installContextOverride = previousContext
                stopSelf(startId)
            }
        }
        return START_NOT_STICKY
    }

    private fun buildArgs(extras: android.os.Bundle): Array<String> {
        val args = mutableListOf(
            "install-apks",
            "--snapshot-dir", requireExtra(extras, EXTRA_SNAPSHOT_DIR),
            "--package-name", requireExtra(extras, EXTRA_PACKAGE_NAME),
            "--user-id", extras.getInt(EXTRA_USER_ID, 0).toString(),
            "--base-apk-name", extras.getString(EXTRA_BASE_APK_NAME, "").orEmpty(),
            "--split-apk-names", extras.getString(EXTRA_SPLIT_APK_NAMES, "").orEmpty(),
            "--allow-downgrade", if (extras.getBoolean(EXTRA_ALLOW_DOWNGRADE, false)) "1" else "0",
        )

        val packageSource = extras.getString(EXTRA_PACKAGE_SOURCE, "")
        if (packageSource.isNotBlank()) {
            args += listOf("--package-source", packageSource)
        }

        val installerPackage = extras.getString(EXTRA_INSTALLER_PACKAGE, "")
        if (installerPackage.isNotBlank()) {
            args += listOf("--installer-package", installerPackage)
        }

        return args.toTypedArray()
    }

    private fun requireExtra(extras: android.os.Bundle, key: String): String =
        extras.getString(key)?.takeIf { it.isNotBlank() } ?: error("missing $key")

    private fun writeResult(resultFile: String?, exitCode: Int, error: String?) {
        if (resultFile.isNullOrBlank()) return
        runCatching {
            File(resultFile).writeText(buildString {
                append("exit_code=").append(exitCode).append('\n')
                if (!error.isNullOrBlank()) {
                    append("error=").append(error.replace('\n', ' ')).append('\n')
                }
            })
        }
    }

    companion object {
        const val EXTRA_RESULT_FILE = "result_file"
        const val EXTRA_SNAPSHOT_DIR = "snapshot_dir"
        const val EXTRA_PACKAGE_NAME = "package_name"
        const val EXTRA_USER_ID = "user_id"
        const val EXTRA_BASE_APK_NAME = "base_apk_name"
        const val EXTRA_SPLIT_APK_NAMES = "split_apk_names"
        const val EXTRA_ALLOW_DOWNGRADE = "allow_downgrade"
        const val EXTRA_PACKAGE_SOURCE = "package_source"
        const val EXTRA_INSTALLER_PACKAGE = "installer_package"
    }
}
