package com.zek.backup.engine.cli

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import com.zek.backup.engine.Engine
import java.io.File
import kotlin.concurrent.thread

/**
 * Broadcast fallback for [HeadlessInstallerService]: some ROMs kill a started
 * service before it can finish, so the same `install-apks` run can be woken
 * with a broadcast instead.
 */
class HeadlessInstallReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context?, intent: Intent?) {
        val appContext = context?.applicationContext ?: return
        val pendingResult = goAsync()
        val extras = intent?.extras
        thread(name = "zek-installer") {
            val previousContext = Engine.installContextOverride
            try {
                Engine.installContextOverride = appContext
                val args = buildArgs(extras)
                val exitCode = HeadlessMain.run(args)
                writeResult(extras?.getString(EXTRA_RESULT_FILE), exitCode, null)
            } catch (t: Throwable) {
                writeResult(extras?.getString(EXTRA_RESULT_FILE), 1, t.message ?: t::class.java.name)
            } finally {
                Engine.installContextOverride = previousContext
                pendingResult.finish()
            }
        }
    }

    private fun buildArgs(extras: android.os.Bundle?): Array<String> {
        val bundle = extras ?: error("missing extras")
        val args = mutableListOf(
            "install-apks",
            "--snapshot-dir", requireExtra(bundle, EXTRA_SNAPSHOT_DIR),
            "--package-name", requireExtra(bundle, EXTRA_PACKAGE_NAME),
            "--user-id", bundle.getInt(EXTRA_USER_ID, 0).toString(),
            "--base-apk-name", bundle.getString(EXTRA_BASE_APK_NAME, "").orEmpty(),
            "--split-apk-names", bundle.getString(EXTRA_SPLIT_APK_NAMES, "").orEmpty(),
            "--allow-downgrade", if (bundle.getBoolean(EXTRA_ALLOW_DOWNGRADE, false)) "1" else "0",
        )

        val packageSource = bundle.getString(EXTRA_PACKAGE_SOURCE, "")
        if (packageSource.isNotBlank()) {
            args += listOf("--package-source", packageSource)
        }

        val installerPackage = bundle.getString(EXTRA_INSTALLER_PACKAGE, "")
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
        const val ACTION_INSTALL_APKS = "com.zek.backup.engine.ACTION_INSTALL_APKS"
    }
}
