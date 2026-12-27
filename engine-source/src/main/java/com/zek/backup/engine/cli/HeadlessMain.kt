package com.zek.backup.engine.cli

import android.app.PendingIntent
import android.content.ContentValues
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInfo
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.content.pm.PermissionInfo
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.os.Build
import android.os.Looper
import com.zek.backup.engine.SNAPSHOT_PROPS_INDIR
import com.zek.backup.engine.BuildConfig
import com.zek.backup.engine.Engine
import com.zek.backup.engine.data.InstalledApp
import com.zek.backup.engine.data.Snapshot
import com.zek.backup.engine.data.DeviceFile
import com.zek.backup.engine.SnapshotPlanner
import com.github.luben.zstd.ZstdInputStream
import com.github.luben.zstd.ZstdOutputStream
import timber.log.Timber
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.security.KeyStore
import java.security.SecureRandom
import java.security.Security
import java.time.LocalDateTime
import java.time.OffsetDateTime
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.Base64
import java.util.UUID
import java.util.zip.CRC32
import java.util.zip.Deflater
import java.util.zip.DeflaterOutputStream
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import java.util.zip.ZipFile
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element

object HeadlessMain {

    private const val MAX_INSTALL_WAIT_MS = 90_000L
    private const val INSTALL_WAIT_NOTE_MS = 20_000L

    // The last session this tool created, so a run that timed out or was killed
    // does not leave its session holding the package manager's install slot.
    private val installSessionStateFile = File("/data/local/tmp/zek-install-session.state")

    @JvmStatic
    fun main(args: Array<String>) {
        System.exit(run(args))
    }

    fun run(args: Array<String>): Int {
        return try {
            Timber.plant(Timber.DebugTree())
            calmSqliteCompatibilityWalFlags()
            dispatch(args)
            0
        } catch (t: Throwable) {
            System.err.println("error: ${t.message ?: t::class.java.simpleName}")
            t.printStackTrace(System.err)
            1
        }
    }

    // SQLiteDatabase consults SQLiteCompatibilityWalFlags on first open, and on
    // Android 14 that reads Settings.Global through the process Application. A
    // headless app_process has no registered Application, so ActivityManager
    // rejects the content-provider lookup with SecurityException. Marking the
    // flags initialized with an empty value uses the framework's own public
    // hook and never touches Settings. Builds without this class ignore it.
    private fun calmSqliteCompatibilityWalFlags() {
        runCatching {
            val flagsClass = Class.forName("android.database.sqlite.SQLiteCompatibilityWalFlags")
            flagsClass.getMethod("init", String::class.java).invoke(null, "")
        }
    }

    private fun dispatch(args: Array<String>) {
        require(args.isNotEmpty()) { usage() }
        val command = args.first()
        val options = parseOptions(args.drop(1))

        when (command) {
            "version" -> commandVersion()
            "package-info" -> commandPackageInfo(options)
            "plan-snapshot" -> commandPlanSnapshot(options)
            "write-props" -> commandWriteProps(options)
            "read-props" -> commandReadProps(options)
            "apk-info" -> commandApkInfo(options)
            "install-apks" -> commandInstallApks(options)
            "codec" -> commandCodec(options)
            "db-info" -> commandDbInfo(options)
            "wifi-parse" -> commandWifiParse(options)
            "snapshots-scan" -> commandSnapshotsScan(options)
            "versions" -> commandVersions(options)
            "keystore-remap" -> commandKeystoreRemap(options)
            "keystore-merge" -> commandKeystoreMerge(options)
            "keystore-inspect" -> commandKeystoreInspect(options)
            "keystore-prefs" -> commandKeystorePrefs(options)
            "selftest" -> commandSelfTest(options)
            else -> error(usage())
        }
    }

    private fun commandVersion() {
        println("engine_version=${BuildConfig.VERSION_NAME}")
        println("backup_version_code=${BuildConfig.MAJOR * 1000 + BuildConfig.MINOR}")
        println("namespace=com.zek.backup.engine")
    }

    // One call answers every package question, so the shell never parses dumpsys output.
    private fun commandPackageInfo(options: Map<String, String>) {
        val packageName = requireOption(options, "package")
        val userId = options["user"]?.toIntOrNull() ?: 0
        val context = obtainInstallContext(userId)
        val packageManager = context.packageManager

        val info = runCatching {
            packageManager.getPackageInfo(packageName, PackageManager.GET_PERMISSIONS)
        }.getOrNull() ?: error("package is not installed for user $userId: $packageName")
        val applicationInfo = info.applicationInfo ?: error("PackageManager returned no application info for $packageName")

        emitShell("package_label", applicationInfo.loadLabel(packageManager).toString())
        emitShell("version_name", info.versionName.orEmpty())
        emitShell("version_code", versionCodeOf(info).toString())
        emitShell("app_uid", applicationInfo.uid.toString())
        emitShell("is_system", if (applicationInfo.flags and ApplicationInfo.FLAG_SYSTEM != 0) "1" else "0")
        emitShell("enabled", if (applicationInfo.enabled) "1" else "0")
        emitShell("source_dir", applicationInfo.sourceDir.orEmpty())
        emitShell("split_source_dirs", applicationInfo.splitSourceDirs?.joinToString("|").orEmpty())
        emitShell("requested_permissions", info.requestedPermissions?.joinToString("|").orEmpty())
        emitShell("granted_permissions", grantedPermissionsOf(info).joinToString("|"))
        emitShell("runtime_permissions", runtimePermissionsOf(packageManager, info).joinToString("|"))
        emitShell("installer_package_name", installerOf(packageManager, applicationInfo, packageName))

        // A backup asks for the package facts and the keystore layout in one
        // engine start; the keystore fields are the inspect command's own, so
        // the key-count read later in the run costs no extra start. The
        // database path is named in the answer so a caller can match it
        // against the database it would otherwise read on its own.
        if (parseBool(options["with-keystore"])) {
            val keystoreDatabase = File(options["keystore-db"] ?: "/data/misc/keystore/persistent.sqlite")
            if (keystoreDatabase.isFile) {
                runCatching { emitKeystoreInspectFields(keystoreDatabase, applicationInfo.uid.toLong()) }
                    .onSuccess { emitShell("keystore_db", keystoreDatabase.path) }
                    .onFailure { emitShell("keystore_error", it.message ?: it::class.java.simpleName) }
            }
        }
    }

    private fun versionCodeOf(info: PackageInfo): Long =
        runCatching { info.longVersionCode }.getOrDefault(info.versionCode.toLong())

    // Snapshot APKs are inspected before install: the archive parser reports the SDK range the APK
    // declares, and the zip entries show which ABIs it actually ships. Both answers come from the
    // file itself, so a snapshot taken on another device can be checked against this one.
    private fun commandApkInfo(options: Map<String, String>) {
        val baseApk = File(requireOption(options, "apk"))
        check(baseApk.isFile) { "apk does not exist: $baseApk" }
        val splitApks = splitPipe(options["split-apks"]).map { File(it) }
        splitApks.forEach { apk -> check(apk.isFile) { "split apk does not exist: $apk" } }

        val packageManager = obtainInstallContext(0).packageManager
        val info = runCatching {
            packageManager.getPackageArchiveInfo(baseApk.absolutePath, 0)
        }.getOrNull()

        emitShell("package_name", info?.packageName.orEmpty())
        emitShell("version_name", info?.versionName.orEmpty())
        emitShell("version_code", info?.let { versionCodeOf(it).toString() }.orEmpty())
        emitShell("min_sdk", info?.applicationInfo?.minSdkVersion?.toString().orEmpty())
        emitShell("target_sdk", info?.applicationInfo?.targetSdkVersion?.toString().orEmpty())

        val abis = sortedSetOf<String>()
        (listOf(baseApk) + splitApks).forEach { apk ->
            runCatching {
                ZipFile(apk).use { zip ->
                    zip.entries().asSequence()
                        .map { entry -> entry.name }
                        .filter { name -> name.startsWith("lib/") }
                        .mapNotNull { name -> name.split('/').getOrNull(1)?.takeIf { it.isNotEmpty() } }
                        .forEach { abi -> abis.add(abi) }
                }
            }
        }
        emitShell("abis", abis.joinToString("|"))
    }

    private fun grantedPermissionsOf(info: PackageInfo): List<String> {
        val requested = info.requestedPermissions ?: return emptyList()
        val flags = info.requestedPermissionsFlags ?: return emptyList()
        return requested.indices
            .filter { index -> index < flags.size && flags[index] and PackageInfo.REQUESTED_PERMISSION_GRANTED != 0 }
            .map { index -> requested[index] }
    }

    // `pm grant` only accepts runtime (dangerous) permissions; normal and signature permissions are
    // fixed at install time and make pm return 255, which used to abort the whole restore.
    private fun runtimePermissionsOf(packageManager: PackageManager, info: PackageInfo): List<String> {
        val requested = info.requestedPermissions ?: return emptyList()
        return requested.filter { name ->
            runCatching {
                val level = packageManager.getPermissionInfo(name, 0).protectionLevel
                level and PermissionInfo.PROTECTION_MASK_BASE == PermissionInfo.PROTECTION_DANGEROUS
            }.getOrDefault(false)
        }
    }

    private fun installerOf(
        packageManager: PackageManager,
        applicationInfo: ApplicationInfo,
        packageName: String,
    ): String {
        // API 31 replaced getInstallerPackageName with an install-source record that also names the
        // store or sideload origin. Root-launched code is not the package's installer, so that record
        // can come back empty on a device where PackageManager still answers the older question, and
        // the older API is gone on newer ones. Ask each and report the first real answer.
        val installSource = runCatching {
            PackageManager::class.java
                .getMethod("getInstallSourceInfo", String::class.java)
                .invoke(packageManager, packageName)
        }.getOrNull()

        if (installSource != null) {
            val sourceClass = installSource.javaClass
            val fromSource = listOf("installingPackageName", "packageSource").firstNotNullOfOrNull { getter ->
                runCatching { sourceClass.getMethod(getter).invoke(installSource) as? String }.getOrNull()
            }
            if (!fromSource.isNullOrEmpty()) return fromSource
        }

        @Suppress("DEPRECATION")
        val legacy = runCatching { packageManager.getInstallerPackageName(packageName) }.getOrNull()
        if (!legacy.isNullOrEmpty()) return legacy

        return runCatching {
            ApplicationInfo::class.java.getField("installerPackageName").get(applicationInfo) as? String
        }.getOrNull().orEmpty()
    }

    private fun commandPlanSnapshot(options: Map<String, String>) {
        val snapshotRoot = deviceRoot(options["backup-root"])

        val appInfo = buildInstalledApp(options)
        val planner = SnapshotPlanner(appInfo, snapshotRoot)

        emitShell("backup_dir", planner.snapshotDir.path)
        emitShell("backup_props_file", planner.propsFile.path)
    }

    private fun commandWriteProps(options: Map<String, String>) {
        val outputPath = requireOption(options, "output")

        val appInfo = buildInstalledApp(options)
        val snapshot = Snapshot(
            installedApp = appInfo,
            takenAt = parseSnapshotDate(options["backup-date"]),
            apkIncluded = parseBool(options["has-apk"]),
            dataIncluded = parseBool(options["has-app-data"]),
            deDataIncluded = parseBool(options["has-device-protected"]),
            keystoreIncluded = parseBool(options["has-keystore"]),
            externalIncluded = parseBool(options["has-external"]),
            obbIncluded = parseBool(options["has-obb"]),
            mediaIncluded = parseBool(options["has-media"]),
            compression = options["compression-type"]?.ifBlank { null },
            cipher = options["cipher-type"]?.ifBlank { null },
            iv = parseIv(options["iv-base64"]),
            arch = options["cpu-arch"]?.ifBlank { null },
            permissions = splitPipe(options["permissions"]),
            ssaid = options["ssaid"]?.ifBlank { null },
            installer = options["installer-package-name"]?.ifBlank { null },
            uid = options["app-uid"]?.toIntOrNull(),
            size = options["size"]?.toLongOrNull() ?: 0L,
            persistent = parseBool(options["persistent"]),
            note = options["note"].orEmpty(),
        )

        val file = DeviceFile.at(outputPath)
        check(file.writeTo(snapshot.encode())) {
            "failed to write $outputPath"
        }
        println(file.path)
    }

    private fun commandReadProps(options: Map<String, String>) {
        val inputPath = requireOption(options, "input")

        val snapshot = Snapshot.read(DeviceFile.at(inputPath))
            ?: error("failed to parse $inputPath")

        emitShell("package_name", snapshot.packageName)
        emitShell("package_label", snapshot.label)
        emitShell("version_name", snapshot.appVersion.orEmpty())
        emitShell("version_code", snapshot.appVersionCode.toString())
        emitShell("profile_id", snapshot.userId.toString())
        emitShell("user_id", snapshot.userId.toString())
        emitShell("app_uid", snapshot.uid?.toString().orEmpty())
        emitShell("source_dir", snapshot.installPath.orEmpty())
        emitShell("split_source_dirs", snapshot.splitPaths.joinToString("|"))
        emitShell("base_apk_name", snapshot.installPath?.let { File(it).name } ?: "")
        emitShell("split_apk_names", snapshot.splitPaths.map { File(it).name }.joinToString("|"))
        emitShell("is_system", if (snapshot.systemApp) "1" else "0")
        emitShell("backup_date", snapshot.takenAt.toString())
        emitShell("compression", snapshot.compression.orEmpty())
        emitShell("compression_type", snapshot.compression.orEmpty())
        emitShell("cipher_type", snapshot.cipher.orEmpty())
        emitShell("iv_base64", encodeIv(snapshot.iv))
        emitShell("cpu_arch", snapshot.arch.orEmpty())
        emitShell("permissions", snapshot.permissions.joinToString("|"))
        emitShell("ssaid", snapshot.ssaid.orEmpty())
        emitShell("installer_package_name", snapshot.installer.orEmpty())
        emitShell("size", snapshot.size.toString())
        emitShell("has_apk", if (snapshot.apkIncluded) "1" else "0")
        emitShell("has_data", if (snapshot.dataIncluded) "1" else "0")
        emitShell("has_app_data", if (snapshot.dataIncluded) "1" else "0")
        emitShell("has_devices_protected_data", if (snapshot.deDataIncluded) "1" else "0")
        emitShell("has_device_protected", if (snapshot.deDataIncluded) "1" else "0")
        emitShell("has_keystore_data", if (snapshot.keystoreIncluded) "1" else "0")
        emitShell("has_keystore", if (snapshot.keystoreIncluded) "1" else "0")
        emitShell("has_external_data", if (snapshot.externalIncluded) "1" else "0")
        emitShell("has_external", if (snapshot.externalIncluded) "1" else "0")
        emitShell("has_obb_data", if (snapshot.obbIncluded) "1" else "0")
        emitShell("has_obb", if (snapshot.obbIncluded) "1" else "0")
        emitShell("has_media_data", if (snapshot.mediaIncluded) "1" else "0")
        emitShell("has_media", if (snapshot.mediaIncluded) "1" else "0")
        emitShell("persistent", if (snapshot.persistent) "1" else "0")
        emitShell("note", snapshot.note)
        emitShell("backup_version_code", snapshot.schemaVersion.toString())
    }

    private fun commandInstallApks(options: Map<String, String>) {
        val packageName = requireOption(options, "package-name")
        val snapshotDir = File(requireOption(options, "snapshot-dir"))
        check(snapshotDir.isDirectory) { "snapshot directory does not exist: $snapshotDir" }

        val userId = options["user-id"]?.toIntOrNull() ?: 0
        val allowDowngrade = parseBool(options["allow-downgrade"])
        val packageSource = parsePackageSource(options["package-source"])
        val installerPackage = options["installer-package"]?.ifBlank { null }
        val apkFiles = resolveApkFiles(
            snapshotDir = snapshotDir,
            baseApkName = options["base-apk-name"]?.ifBlank { null },
            splitApkNames = splitPipe(options["split-apk-names"]),
        )

        val context = obtainInstallContext(userId)
        val packageInstaller = context.packageManager.packageInstaller
        abortStaleInstallSession(packageInstaller)
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            tryInvokeStringSetter("setAppPackageName", packageName)
            setInstallReason(PackageManager.INSTALL_REASON_USER)
            setSize(apkFiles.sumOf { it.length() })
            tryInvokeIntSetter("setPackageSource", packageSource)
            if (installerPackage != null) {
                tryInvokeStringSetter("setInstallerPackageName", installerPackage)
            }
            tryInvokeBooleanSetter("setRequestDowngrade", allowDowngrade)
            trySetRequireUserActionNotRequired()
        }

        val sessionId = packageInstaller.createSession(params)
        runCatching { installSessionStateFile.writeText(sessionId.toString()) }
        packageInstaller.openSession(sessionId).use { session ->
            apkFiles.forEach { apkFile ->
                session.openWrite(apkFile.name, 0, apkFile.length()).use { output ->
                    FileInputStream(apkFile).use { input ->
                        input.copyTo(output)
                    }
                    session.fsync(output)
                }
            }
            commitSession(
                context,
                session,
                sessionId,
                packageInstaller,
                context.packageManager,
                packageName,
                apkVersionCode(context.packageManager, apkFiles.first()),
            )
        }

        emitShell("session_id", sessionId.toString())
        emitShell("package_source", packageSource.toString())
        if (installerPackage != null) {
            emitShell("installer_package_name", installerPackage)
        }
    }

    private fun buildInstalledApp(options: Map<String, String>) = InstalledApp(
        packageName = requireOption(options, "package-name"),
        label = options["package-label"] ?: requireOption(options, "package-name"),
        appVersion = options["version-name"] ?: "-",
        appVersionCode = options["version-code"]?.toIntOrNull() ?: 0,
        userId = options["profile-id"]?.toIntOrNull() ?: 0,
        installPath = options["source-dir"]?.ifBlank { null },
        splitPaths = splitPipe(options["split-source-dirs"]).toTypedArray(),
        systemApp = parseBool(options["is-system"]),
        permissions = splitPipe(options["permissions"]),
    )

    private fun deviceRoot(path: String?): DeviceFile =
        DeviceFile.at(path)

    private fun parseOptions(args: List<String>): Map<String, String> {
        val options = linkedMapOf<String, String>()
        var index = 0
        while (index < args.size) {
            val token = args[index]
            require(token.startsWith("--")) { "expected --option, got '$token'" }
            val key = token.removePrefix("--")
            val value = args.getOrNull(index + 1)
                ?: error("missing value for --$key")
            options[key] = value
            index += 2
        }
        return options
    }

    private fun parseBool(value: String?): Boolean =
        when (value?.trim()?.lowercase()) {
            null, "", "0", "false", "no" -> false
            "1", "true", "yes" -> true
            else -> error("invalid boolean value '$value'")
        }

    private fun parseSnapshotDate(value: String?): LocalDateTime {
        if (value.isNullOrBlank()) return LocalDateTime.now()
        return runCatching { LocalDateTime.parse(value, DateTimeFormatter.ISO_LOCAL_DATE_TIME) }.getOrElse {
            runCatching { OffsetDateTime.parse(value).toLocalDateTime() }.getOrElse {
                runCatching { OffsetDateTime.parse(value, DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ssZ")).toLocalDateTime() }.getOrElse {
                    runCatching { ZonedDateTime.parse(value).toLocalDateTime() }.getOrElse {
                        runCatching { LocalDateTime.parse(value, DateTimeFormatter.ofPattern("yyyy-MM-dd-HH-mm-ss-SSS")) }
                            .getOrElse {
                                LocalDateTime.parse(value, DateTimeFormatter.ofPattern("yyyy-MM-dd-HH-mm-ss"))
                            }
                    }
                }
            }
        }
    }

    private fun parseIv(value: String?): ByteArray? =
        when {
            value.isNullOrBlank() -> byteArrayOf()
            else -> Base64.getDecoder().decode(value)
        }

    private fun encodeIv(value: ByteArray?): String =
        if (value == null || value.isEmpty()) "" else Base64.getEncoder().encodeToString(value)

    private fun splitPipe(value: String?): List<String> =
        value
            ?.split('|')
            ?.map { it.trim() }
            ?.filter { it.isNotEmpty() }
            .orEmpty()

    private fun requireOption(options: Map<String, String>, key: String): String =
        options[key]?.takeIf { it.isNotBlank() } ?: error("missing --$key")

    private fun resolveApkFiles(
        snapshotDir: File,
        baseApkName: String?,
        splitApkNames: List<String>,
    ): List<File> {
        val resolvedBase = when {
            !baseApkName.isNullOrBlank() -> File(snapshotDir, baseApkName)
            File(snapshotDir, "base.apk").isFile -> File(snapshotDir, "base.apk")
            else -> snapshotDir.listFiles()
                ?.filter { it.isFile && it.extension == "apk" }
                ?.sortedBy { it.name }
                ?.firstOrNull()
        } ?: error("no base apk found in $snapshotDir")

        check(resolvedBase.isFile) { "base apk is missing: ${resolvedBase.absolutePath}" }

        val splitFiles = if (splitApkNames.isNotEmpty()) {
            splitApkNames.map { splitName ->
                File(snapshotDir, splitName).also { splitFile ->
                    check(splitFile.isFile) { "split apk is missing: ${splitFile.absolutePath}" }
                }
            }
        } else {
            snapshotDir.listFiles()
                ?.filter { it.isFile && it.extension == "apk" && it.name != resolvedBase.name }
                ?.sortedBy { it.name }
                .orEmpty()
        }

        return listOf(resolvedBase) + splitFiles
    }

    private fun obtainInstallContext(userId: Int): Context {
        Engine.installContextOverride?.let { return it }

        // Headless engine is launched via app_process; some ROMs/Android builds
        // don't have a Looper prepared on the current thread, which breaks
        // ActivityThread initialization (Handler requires a Looper).
        // This is needed so PackageInstaller engine can run reliably.
        runCatching {
            if (Looper.myLooper() == null) {
                Looper.prepare()
            }
        }

        val activityThreadClass = Class.forName("android.app.ActivityThread")

        // Avoid ActivityThread.getSystemContext() because on MIUI it can trigger
        // theme/resource parsing and crash headless processes.
        val baseContext = runCatching {
            val activityThread = activityThreadClass.getMethod("currentActivityThread").invoke(null)
            if (activityThread != null) {
                // 1) public getApplication()
                val appObj = runCatching { activityThreadClass.getMethod("getApplication").invoke(activityThread) }.getOrNull()
                (appObj as? Context)?.let { return@runCatching it }

                // 2) mInitialApplication (private)
                val initAppObj = runCatching {
                    val f = activityThreadClass.getDeclaredField("mInitialApplication")
                    f.isAccessible = true
                    f.get(activityThread)
                }.getOrNull()
                (initAppObj as? Context)?.let { return@runCatching it }

                // 3) mAllApplications (private container)
                val allAppsObj = runCatching {
                    val f = activityThreadClass.getDeclaredField("mAllApplications")
                    f.isAccessible = true
                    f.get(activityThread)
                }.getOrNull()
                val ctxFromAllApps = when (allAppsObj) {
                    is Map<*, *> -> allAppsObj.values.firstOrNull() as? Context
                    is Iterable<*> -> allAppsObj.firstOrNull() as? Context
                    else -> null
                }
                ctxFromAllApps?.let { return@runCatching it }
            }

            throw IllegalStateException("no ActivityThread Context")
        }.getOrElse {
            // Some headless launchers don't have an application instance, so
            // fall back to the system context path that Android exposes for
            // framework-level callers.
            runCatching {
                val activityThread = activityThreadClass.getMethod("systemMain").invoke(null)
                activityThreadClass.getMethod("getSystemContext").invoke(activityThread) as Context
            }.getOrElse {
                // Final fallback to AppGlobals initial application (and private field).
                val appGlobalsClass = Class.forName("android.app.AppGlobals")

                val initialAppObj = runCatching { appGlobalsClass.getMethod("getInitialApplication").invoke(null) }.getOrNull()
                val ctx1 = initialAppObj as? Context

                val initFieldObj = runCatching {
                    val f = appGlobalsClass.getDeclaredField("mInitialApplication")
                    f.isAccessible = true
                    f.get(null)
                }.getOrNull() as? Context

                ctx1 ?: initFieldObj ?: throw IllegalStateException("AppGlobals initial application unavailable")
            }
        }

        if (userId == 0) return baseContext

        return runCatching {
            val userHandleClass = Class.forName("android.os.UserHandle")
            val userHandle = userHandleClass.getMethod("of", Int::class.javaPrimitiveType).invoke(null, userId)
            Context::class.java
                .getMethod("createContextAsUser", userHandleClass, Int::class.javaPrimitiveType)
                .invoke(baseContext, userHandle, 0) as Context
        }.getOrElse { baseContext }
    }

    private fun PackageInstaller.SessionParams.tryInvokeBooleanSetter(methodName: String, value: Boolean) {
        runCatching {
            javaClass.getMethod(methodName, Boolean::class.javaPrimitiveType).invoke(this, value)
        }
    }

    private fun PackageInstaller.SessionParams.tryInvokeIntSetter(methodName: String, value: Int) {
        runCatching {
            javaClass.getMethod(methodName, Int::class.javaPrimitiveType).invoke(this, value)
        }
    }

    private fun PackageInstaller.SessionParams.tryInvokeStringSetter(methodName: String, value: String) {
        runCatching {
            javaClass.getMethod(methodName, String::class.java).invoke(this, value)
        }
    }

    private fun PackageInstaller.SessionParams.trySetRequireUserActionNotRequired() {
        runCatching {
            val method = javaClass.getMethod("setRequireUserAction", Int::class.javaPrimitiveType)
            val field = javaClass.getField("USER_ACTION_NOT_REQUIRED")
            method.invoke(this, field.getInt(null))
        }
    }

    private fun parsePackageSource(value: String?): Int {
        val normalized = value?.trim()?.lowercase().orEmpty()
        return when (normalized) {
            "", "store", "play", "play-store", "playstore" -> PackageInstaller.PACKAGE_SOURCE_STORE
            "unspecified" -> PackageInstaller.PACKAGE_SOURCE_UNSPECIFIED
            "other" -> PackageInstaller.PACKAGE_SOURCE_OTHER
            "local", "local-file" -> PackageInstaller.PACKAGE_SOURCE_LOCAL_FILE
            "downloaded", "downloaded-file" -> PackageInstaller.PACKAGE_SOURCE_DOWNLOADED_FILE
            else -> error("invalid package source '$value'")
        }
    }

    // Codecs live here so no phone needs a zstd or openssl binary: one path, every device.
    private const val CODEC_MAGIC = "NBENC1"
    private const val SALT_LENGTH = 16
    private const val GCM_IV_LENGTH = 12
    private const val GCM_TAG_LENGTH = 16
    private const val PBKDF2_ITERATIONS = 120_000

    // Written by androidx security-crypto itself, so a file carrying either name is one whose values
    // the app can only read back through its own keystore key.
    private val ANDROIDX_PREFS_MARKERS = listOf(
        "key_keyset" to "__androidx_security_crypto_encrypted_prefs_key_keyset__",
        "value_keyset" to "__androidx_security_crypto_encrypted_prefs_value_keyset__",
    )

    private val KEYSTORE_PROVIDER_CLASSES = listOf(
        "android.security.keystore2.AndroidKeyStoreProvider",
        "android.security.keystore.AndroidKeyStoreProvider",
    )

    private val KEYSTORE_GCM_SPI_CLASSES = listOf(
        "android.security.keystore2.AndroidKeyStoreAuthenticatedAESCipherSpi\$GCM\$NoPadding",
        "android.security.keystore.AndroidKeyStoreAuthenticatedAESCipherSpi\$GCM\$NoPadding",
        "android.security.keystore2.AndroidKeyStoreAuthenticatedAESCipherSpi\$GCM",
        "android.security.keystore.AndroidKeyStoreAuthenticatedAESCipherSpi\$GCM",
    )

    private fun commandCodec(options: Map<String, String>) {
        val mode = requireOption(options, "mode")
        val format = options["format"]?.ifBlank { null } ?: "none"
        val password = options["password"]?.ifBlank { null }
        val level = options["level"]?.trim()?.toIntOrNull()
        val input = File(requireOption(options, "input"))
        val output = File(requireOption(options, "output"))

        check(mode == "compress" || mode == "decompress") { "codec mode must be compress or decompress" }
        check(format == "none" || format == "no" || format == "gz" || format == "zst") { "unsupported format '$format'" }
        check(input.isFile) { "input file does not exist: $input" }
        if (mode == "compress" && level != null) {
            // The level travels inside the archive's own format, so decompression never needs it;
            // it is a compression-time choice only and must be rejected when it cannot apply.
            when (format) {
                "gz" -> check(level in 1..9) { "gzip level must be 1..9, got $level" }
                "zst" -> check(level in 1..22) { "zstd level must be 1..22, got $level" }
            }
        }
        if (format == "zst") {
            val status = ensureZstdLibrary()
            check(status.startsWith("loaded")) { "zstd unavailable: $status" }
        }

        output.parentFile?.mkdirs()

        if (mode == "compress") {
            var cipherType = ""
            var ivBase64 = ""
            FileInputStream(input).use { source ->
                val buffered = BufferedOutputStream(FileOutputStream(output), 64 * 1024)
                val payload: OutputStream = if (password != null) {
                    val random = SecureRandom()
                    val salt = ByteArray(SALT_LENGTH).also { random.nextBytes(it) }
                    val cipher = newCipher(Cipher.ENCRYPT_MODE, password, salt, null)
                    buffered.write(CODEC_MAGIC.toByteArray(Charsets.ISO_8859_1))
                    buffered.write(salt)
                    buffered.write(cipher.iv)
                    cipherType = "aes-256-gcm"
                    ivBase64 = Base64.getEncoder().encodeToString(cipher.iv)
                    CipherSink(cipher, buffered)
                } else {
                    buffered
                }
                val sink: OutputStream = when (format) {
                    // Android's GZIPOutputStream exposes no deflater, so a requested level
                    // writes the gzip container by hand; the bytes are ordinary gzip that
                    // every gzip implementation reads back.
                    "gz" -> if (level != null) GzipLevelStream(payload, level) else GZIPOutputStream(payload)
                    "zst" -> if (level != null) ZstdOutputStream(payload, level) else ZstdOutputStream(payload)
                    else -> payload
                }
                source.copyTo(sink, 64 * 1024)
                sink.close()
            }
            emitShell("cipher_type", cipherType)
            emitShell("iv_base64", ivBase64)
            if (level != null && (format == "gz" || format == "zst")) {
                emitShell("compression_level", level.toString())
            }
        } else {
            val buffered = BufferedInputStream(FileInputStream(input), 64 * 1024)
            val source: InputStream = if (startsWithMagic(buffered)) {
                check(password != null) { "archive is encrypted but no password was given" }
                val salt = ByteArray(SALT_LENGTH)
                val iv = ByteArray(GCM_IV_LENGTH)
                readFully(buffered, salt)
                readFully(buffered, iv)
                CipherSource(newCipher(Cipher.DECRYPT_MODE, password, salt, iv), buffered)
            } else {
                check(password == null) { "a password was given but the archive is not encrypted" }
                buffered
            }
            val decoded: InputStream = when (format) {
                "gz" -> GZIPInputStream(source)
                "zst" -> ZstdInputStream(source)
                else -> source
            }
            val sink = BufferedOutputStream(FileOutputStream(output), 64 * 1024)
            decoded.copyTo(sink, 64 * 1024)
            decoded.close()
            sink.close()
        }
    }

    // Android's GZIPOutputStream offers no way to carry a deflater, so the gzip container is
    // written here for a requested compression level: a fixed header, a DeflaterOutputStream
    // running the chosen level in nowrap mode, and the CRC32 and size trailer the format
    // requires. The result is ordinary gzip, byte-for-byte readable by every gzip tool.
    private class GzipLevelStream(
        private val sink: OutputStream,
        level: Int,
    ) : OutputStream() {

        private companion object {
            // magic, deflate, no flags, no mtime, no xfl, unknown operating system.
            val GZIP_HEADER = byteArrayOf(0x1f, 0x8b.toByte(), 0x08, 0, 0, 0, 0, 0, 0, 0xff.toByte())
        }

        private val deflaterStream = DeflaterOutputStream(sink, Deflater(level, true))
        private val crc = CRC32()
        private var totalIn = 0L
        private var headerWritten = false

        override fun write(singleByte: Int) {
            ensureHeader()
            crc.update(singleByte)
            totalIn += 1
            deflaterStream.write(singleByte)
        }

        override fun write(buffer: ByteArray, offset: Int, length: Int) {
            ensureHeader()
            crc.update(buffer, offset, length)
            totalIn += length
            deflaterStream.write(buffer, offset, length)
        }

        private fun ensureHeader() {
            if (headerWritten) return
            headerWritten = true
            sink.write(GZIP_HEADER)
        }

        override fun close() {
            ensureHeader()
            deflaterStream.finish()
            val crcValue = crc.value
            val sizeValue = totalIn and 0xFFFFFFFFL
            sink.write(
                byteArrayOf(
                    (crcValue and 0xFF).toByte(),
                    ((crcValue shr 8) and 0xFF).toByte(),
                    ((crcValue shr 16) and 0xFF).toByte(),
                    ((crcValue shr 24) and 0xFF).toByte(),
                    (sizeValue and 0xFF).toByte(),
                    ((sizeValue shr 8) and 0xFF).toByte(),
                    ((sizeValue shr 16) and 0xFF).toByte(),
                    ((sizeValue shr 24) and 0xFF).toByte(),
                ),
            )
            sink.flush()
            sink.close()
        }
    }

    // Reports what a SQLite file holds and folds its write-ahead log into the main file, so a copy
    // taken right after is a complete, consistent database. The special backups checkpoint the
    // telephony provider databases before copying them, and verify the restored files afterwards.
    private fun commandDbInfo(options: Map<String, String>) {
        val file = File(requireOption(options, "file"))
        check(file.isFile) { "database does not exist: $file" }

        val handle = SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE)
        try {
            val journalMode = runCatching {
                handle.rawQuery("pragma journal_mode", null).use { cursor ->
                    if (cursor.moveToFirst()) cursor.getString(0) else "?"
                }
            }.getOrDefault("?")
            emitShell("journal_mode", journalMode)

            if (journalMode.equals("wal", ignoreCase = true)) {
                // busy/log/truncated: what TRUNCATE could fold at this moment. A "0/…" first column
                // means the log was busy and part of it stayed outside the main file.
                val checkpoint = runCatching {
                    handle.rawQuery("pragma wal_checkpoint(TRUNCATE)", null).use { cursor ->
                        if (cursor.moveToFirst()) "${cursor.getInt(0)}/${cursor.getInt(1)}/${cursor.getInt(2)}" else "?"
                    }
                }.getOrDefault("error")
                emitShell("checkpoint", checkpoint)
            }

            emitShell("db_size", file.length().toString())

            for (table in DB_TABLES_OF_INTEREST) {
                val count = runCatching {
                    handle.rawQuery("select count(*) from $table", null).use { cursor ->
                        if (cursor.moveToFirst()) cursor.getLong(0) else -1L
                    }
                }.getOrDefault(-1L)
                if (count >= 0) emitShell("count_$table", count.toString())
            }

            val tables = runCatching {
                handle.rawQuery("select name from sqlite_master where type = 'table' order by name", null).use { cursor ->
                    buildString {
                        while (cursor.moveToNext()) {
                            val name = cursor.getString(0) ?: continue
                            if (isNotEmpty()) append('|')
                            append(name)
                        }
                    }
                }
            }.getOrDefault("")
            emitShell("tables", tables)
        } finally {
            handle.close()
        }
    }

    private val DB_TABLES_OF_INTEREST = listOf("sms", "part", "pdu", "mms", "threads", "calls", "raw_contacts")

    // The wifi module keeps its networks in WifiConfigStore.xml, but copying that file to another
    // device does not carry the networks: the module re-keys them per device. `cmd wifi add-network`
    // is the supported way back in, so the XML is parsed here and the commands are emitted as a
    // script; the restore runs that script and the XML stays as the record of what was captured.
    private fun commandWifiParse(options: Map<String, String>) {
        val file = File(requireOption(options, "file"))
        check(file.isFile) { "wifi config does not exist: $file" }

        val networks = file.inputStream().use { input -> parseWifiNetworks(input) }
        val restorable = networks.count { it.restorable }
        val skipped = networks.size - restorable

        emitShell("network_count", networks.size.toString())
        emitShell("restorable_count", restorable.toString())
        emitShell("skipped_count", skipped.toString())

        networks.forEach { network ->
            emitShell(
                "network",
                "{\"ssid\":\"${jsonEscape(network.ssid)}\"," +
                    "\"pre_shared_key\":${network.preSharedKey?.let { "\"${jsonEscape(it)}\"" } ?: "null"}," +
                    "\"hidden\":${network.hidden}," +
                    "\"security\":\"${network.security}\"," +
                    "\"auto_join\":${network.autoJoin}," +
                    "\"mac_randomized\":${network.macRandomized}," +
                    "\"restorable\":${network.restorable}," +
                    "\"command\":\"${jsonEscape(network.command)}\"}",
            )
        }

        options["out-json"]?.ifBlank { null }?.let { target ->
            val json = buildString {
                appendLine("[")
                networks.forEachIndexed { index, network ->
                    append("  {\"ssid\":\"${jsonEscape(network.ssid)}\",")
                    append("\"pre_shared_key\":${network.preSharedKey?.let { "\"${jsonEscape(it)}\"" } ?: "null"},")
                    append("\"hidden\":${network.hidden},")
                    append("\"security\":\"${network.security}\",")
                    append("\"auto_join\":${network.autoJoin},")
                    append("\"mac_randomized\":${network.macRandomized},")
                    append("\"restorable\":${network.restorable},")
                    append("\"command\":\"${jsonEscape(network.command)}\"}")
                    if (index < networks.size - 1) appendLine(",") else appendLine()
                }
                appendLine("]")
            }
            File(target).writeText(json)
            emitShell("out_json", target)
        }

        options["out-sh"]?.ifBlank { null }?.let { target ->
            val script = buildString {
                appendLine("#!/system/bin/sh")
                appendLine("# Generated by the zek engine from WifiConfigStore.xml; one network per line.")
                networks.filter { it.restorable }.forEach { network ->
                    appendLine(network.command)
                }
            }
            File(target).writeText(script)
            emitShell("out_sh", target)
        }
    }

    private data class WifiNetworkRecord(
        val ssid: String,
        val preSharedKey: String?,
        val hidden: Boolean,
        val security: String,
        val autoJoin: Boolean,
        val macRandomized: Boolean,
        val restorable: Boolean,
        val command: String,
    )

    private fun parseWifiNetworks(stream: java.io.InputStream): List<WifiNetworkRecord> {
        val document = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(stream)
        document.documentElement.normalize()

        val records = mutableListOf<WifiNetworkRecord>()
        val networkNodes = document.getElementsByTagName("Network")
        for (index in 0 until networkNodes.length) {
            val network = networkNodes.item(index) as? Element ?: continue
            runCatching { parseWifiNetwork(network) }.getOrNull()?.let { records.add(it) }
        }
        return records
    }

    private fun parseWifiNetwork(network: Element): WifiNetworkRecord {
        val config = network.firstChildElement("WifiConfiguration") ?: error("missing WifiConfiguration")
        val ssid = unquoteAndroidString(config.namedString("SSID") ?: error("missing SSID"))
        val preSharedKey = config.namedString("PreSharedKey")?.let { unquoteAndroidString(it) }?.ifEmpty { null }
        val hidden = config.namedBoolean("HiddenSSID") ?: false
        val macRandom = (config.namedInt("MacRandomizationSetting") ?: 0) != 0
        val security = wifiSecurityName(config.namedByteArray("AllowedKeyMgmt").orEmpty(), hasWepKey(network))

        val autoJoin = config.namedBoolean("AutoJoinEnabled")
            ?: run {
                // A boolean field on Android 10 and newer; the selection status is the older signal.
                val selection = network.firstChildElement("NetworkStatus")?.namedString("SelectionStatus")
                selection == null || selection == "NETWORK_SELECTION_ENABLED"
            }

        val restorable = security != "wpa-eap"
        val command = if (restorable) {
            buildWifiAddNetworkCommand(ssid, security, preSharedKey, hidden, autoJoin)
        } else {
            ""
        }

        return WifiNetworkRecord(ssid, preSharedKey, hidden, security, autoJoin, macRandom, restorable, command)
    }

    // The KeyMgmt bitmask follows frameworks/base WifiConfiguration.KeyMgmt: bit 0 NONE, bit 1
    // WPA_PSK, bit 2 WPA_EAP, bit 3 IEEE8021X, bit 7 SAE, bit 8 OWE. Java stores it little-endian.
    private fun wifiSecurityName(keyMgmtHex: String, hasWepKey: Boolean): String {
        val bytes = keyMgmtHex.trim().chunked(2).mapNotNull { it.toIntOrNull(16)?.toByte() }.toByteArray()
        val byte0 = bytes.getOrNull(0)?.toInt()?.and(0xFF) ?: 0
        val byte1 = bytes.getOrNull(1)?.toInt()?.and(0xFF) ?: 0

        val isNone = byte0 and 0x01 != 0
        val isPsk = byte0 and 0x02 != 0
        val isEap = byte0 and 0x04 != 0
        val is8021x = byte0 and 0x08 != 0
        val isSae = byte0 and 0x80 != 0
        val isOwe = byte1 and 0x01 != 0

        return when {
            isEap || is8021x -> "wpa-eap"
            isPsk && isSae -> "wpa2-wpa3"
            isSae -> "wpa3-sae"
            isPsk -> "wpa-psk"
            isOwe -> "owe"
            isNone && hasWepKey -> "wep"
            else -> "open"
        }
    }

    // WEP keys appear as <null name="WEPKeys"/> when absent and as content-carrying elements when
    // present; the name attribute is what identifies them, whatever the element's own tag is.
    private fun hasWepKey(network: Element): Boolean {
        val all = network.getElementsByTagName("*")
        for (index in 0 until all.length) {
            val element = all.item(index) as? Element ?: continue
            if (element.getAttribute("name") != "WEPKeys") continue
            val text = element.textContent.trim()
            if (text.isNotEmpty() && text != "null") return true
        }
        return false
    }

    private fun buildWifiAddNetworkCommand(
        ssid: String,
        security: String,
        preSharedKey: String?,
        hidden: Boolean,
        autoJoin: Boolean,
    ): String {
        val securityArg = when (security) {
            "open" -> "open"
            "owe" -> "owe"
            "wep", "wpa-psk" -> "wpa2"
            "wpa3-sae", "wpa2-wpa3" -> "wpa3"
            else -> error("unsupported security '$security'")
        }
        val ssidHex = ssid.toByteArray(Charsets.UTF_8).joinToString("") { "%02x".format(it) }

        return buildString {
            append("cmd wifi add-network $ssidHex $securityArg")
            if (preSharedKey != null) {
                append(" '").append(preSharedKey.replace("'", "'\\''")).append('\'')
            }
            append(" -x")
            if (hidden) append(" -h")
            if (!autoJoin) append(" -d")
        }
    }

    private fun unquoteAndroidString(value: String): String =
        if (value.length >= 2 && value.startsWith("\"") && value.endsWith("\"")) {
            value.substring(1, value.length - 1)
        } else {
            value
        }

    private fun jsonEscape(value: String): String = buildString {
        value.forEach { char ->
            when (char) {
                '"' -> append("\\\"")
                '\\' -> append("\\\\")
                '\n' -> append("\\n")
                '\r' -> append("\\r")
                '\t' -> append("\\t")
                else -> if (char.code < 0x20) append("\\u%04x".format(char.code)) else append(char)
            }
        }
    }

    private fun Element.firstChildElement(tagName: String): Element? =
        childNodes.let { nodes ->
            (0 until nodes.length).asSequence()
                .mapNotNull { nodes.item(it) as? Element }
                .firstOrNull { it.tagName == tagName }
        }

    private fun Element.namedString(fieldName: String): String? =
        namedElement("string", fieldName)?.textContent?.takeIf { it.isNotBlank() }

    private fun Element.namedBoolean(fieldName: String): Boolean? =
        namedElement("boolean", fieldName)?.getAttribute("value")?.equals("true", ignoreCase = true)

    private fun Element.namedInt(fieldName: String): Int? =
        namedElement("int", fieldName)?.getAttribute("value")?.toIntOrNull()

    private fun Element.namedByteArray(fieldName: String): String? =
        namedElement("byte-array", fieldName)?.textContent?.trim()

    private fun Element.namedElement(tag: String, fieldName: String): Element? =
        getElementsByTagName(tag)
            .let { nodes -> (0 until nodes.length).mapNotNull { nodes.item(it) as? Element } }
            .firstOrNull { it.getAttribute("name") == fieldName }
            ?.takeUnless { it.tagName == "null" }

    // Reads every snapshot's metadata under a snapshot root and prints one TSV line per snapshot, so
    // outdated, housekeeping and manifest answer from the files instead of one engine start per
    // package. Columns, tab separated:
    //   package, snapshot, state, version_code, version_name, backup_date, size,
    //   compression, cipher, has_apk, has_data, has_keystore, profile_id
    // A snapshot whose metadata is missing or unparseable is reported with state=damaged.
    private fun commandSnapshotsScan(options: Map<String, String>) {
        val root = File(requireOption(options, "root"))
        check(root.isDirectory) { "snapshot root does not exist: $root" }
        val latestOnly = parseBool(options["latest-only"])

        val packageDirs = root.listFiles { candidate -> candidate.isDirectory }
            ?.filter { !it.name.startsWith(".") && it.name != "_traces" && it.name != "_special" }
            ?.sortedBy { it.name }
            .orEmpty()

        for (packageDir in packageDirs) {
            val snapshotDirs = packageDir.listFiles { candidate -> candidate.isDirectory }
                ?.filter { !it.name.endsWith(".zek-damaged") }
                ?.sortedByDescending { it.lastModified() }
                .orEmpty()

            val rows = snapshotDirs.map { snapshotDir ->
                val propsFile = File(packageDir, "${snapshotDir.name}.properties").takeIf { it.isFile }
                    ?: File(snapshotDir, SNAPSHOT_PROPS_INDIR).takeIf { it.isFile }

                val snapshot = propsFile?.let { candidate ->
                    runCatching { Snapshot.parse(candidate.readText()) }.getOrNull()
                }

                val row = if (snapshot != null) {
                    arrayOf(
                        packageDir.name,
                        snapshotDir.name,
                        "ok",
                        snapshot.appVersionCode.toString(),
                        snapshot.appVersion.orEmpty(),
                        snapshot.takenAt.toString(),
                        snapshot.size.toString(),
                        snapshot.compression.orEmpty(),
                        snapshot.cipher.orEmpty(),
                        if (snapshot.apkIncluded) "1" else "0",
                        if (snapshot.holdsData) "1" else "0",
                        if (snapshot.keystoreIncluded) "1" else "0",
                        snapshot.userId.toString(),
                    )
                } else {
                    arrayOf(
                        packageDir.name,
                        snapshotDir.name,
                        "damaged",
                        "",
                        "",
                        "",
                        "",
                        "",
                        "",
                        "",
                        "",
                        "",
                        "",
                    )
                }
                Pair(snapshot?.takenAt, row)
            }.sortedWith(
                // Stable: rows already arrive newest-first by directory mtime, so snapshots that
                // carry the same backup date keep that order, and damaged rows sort last
                // (an empty date sorts below every ISO-8601 string).
                compareByDescending<Pair<String?, Array<String>>> { it.first ?: "" },
            )

            val selected = if (latestOnly && rows.isNotEmpty()) listOf(rows.first()) else rows
            selected.forEach { println(it.second.joinToString("\t")) }
        }
    }

    // Installed version facts for many packages in one engine start. One TSV line per package:
    //   package <TAB> version_code <TAB> version_name <TAB> app_uid
    // version_code is "absent" when the package is not installed for the user.
    private fun commandVersions(options: Map<String, String>) {
        val userId = options["user"]?.toIntOrNull() ?: 0
        val packages = splitPipe(options["packages"])
        val packageManager = obtainInstallContext(userId).packageManager

        for (packageName in packages) {
            val info = runCatching { packageManager.getPackageInfo(packageName, 0) }.getOrNull()
            if (info == null) {
                println("$packageName\tabsent\t\t")
                continue
            }
            val applicationInfo = info.applicationInfo
            println(
                "$packageName\t${versionCodeOf(info)}\t${info.versionName.orEmpty()}\t${applicationInfo?.uid ?: ""}",
            )
        }
    }

    private fun readFully(stream: InputStream, target: ByteArray) {
        var offset = 0
        while (offset < target.size) {
            val read = stream.read(target, offset, target.size - offset)
            check(read > 0) { "encrypted archive header is truncated" }
            offset += read
        }
    }

    // app_process launched from a plain CLASSPATH has no native library path into the APK, so the
    // bundled zstd library is unpacked next to the APK once and loaded by absolute path.
    private fun engineApkPath(): String? {
        val fromCodeSource = runCatching {
            HeadlessMain::class.java.protectionDomain.codeSource.location.path
        }.getOrNull()?.ifBlank { null }
        if (fromCodeSource != null) return fromCodeSource
        // A CLASSPATH launch has no CodeSource, so read the path the launcher passed in.
        return System.getProperty("java.class.path")
            ?.split(':', ';')
            ?.firstOrNull { it.endsWith(".apk") }
    }

    private fun ensureZstdLibrary(): String {
        val apkPath = engineApkPath() ?: return "no apk path"
        val abi = Build.SUPPORTED_ABIS.firstOrNull()?.ifBlank { null }
            ?: System.getProperty("os.arch")?.ifBlank { null } ?: return "no abi"

        val entryName = runCatching {
            ZipFile(apkPath).use { zip ->
                zip.entries().asSequence().map { it.name }
                    .firstOrNull { it.startsWith("lib/$abi/") && it.endsWith(".so") }
            }
        }.getOrElse { failure -> return "zip:${failure.message}" } ?: return "no entry for $abi"

        val apk = File(apkPath)
        val target = File(File(apk.parentFile, "native-lib"), File(entryName).name)
        if (!target.isFile || target.length() <= 0L) {
            runCatching {
                target.parentFile?.mkdirs()
                ZipFile(apkPath).use { zip ->
                    val entry = zip.getEntry(entryName) ?: return@use
                    zip.getInputStream(entry).use { input ->
                        FileOutputStream(target).use { output -> input.copyTo(output) }
                    }
                }
            }.onFailure { failure -> return "extract:${failure.message}" }
        }

        // Load before zstd-jni's own loader runs, then tell zstd-jni's Native
        // helper that the library is already loaded. Without assumeLoaded(),
        // zstd-jni's static initializer calls System.loadLibrary() which fails
        // on older Android linkers (Android 8/9) even though the same .so is
        // already mapped by absolute path.
        return runCatching {
            System.load(target.absolutePath)
            runCatching {
                val nativeHelper = Class.forName("com.github.luben.zstd.util.Native")
                nativeHelper.getMethod("assumeLoaded").invoke(null)
            }
            "loaded:${target.absolutePath}"
        }.getOrElse { failure -> "load:${failure.message}" }
    }

    // Conscrypt's CipherInputStream/CipherOutputStream mis-handle AES/GCM on some Android
    // builds, so the cipher is driven chunk by chunk here instead.
    private class CipherSink(
        private val cipher: Cipher,
        private val sink: OutputStream,
    ) : OutputStream() {

        override fun write(singleByte: Int) {
            cipher.update(byteArrayOf(singleByte.toByte()))?.let { sink.write(it) }
        }

        override fun write(buffer: ByteArray, offset: Int, length: Int) {
            cipher.update(buffer, offset, length)?.let { sink.write(it) }
        }

        override fun close() {
            cipher.doFinal()?.let { sink.write(it) }
            sink.flush()
        }
    }

    private class CipherSource(
        private val cipher: Cipher,
        private val source: InputStream,
    ) : InputStream() {

        private companion object {
            const val TAG_LENGTH = 16
        }

        private val readBuffer = ByteArray(64 * 1024)
        private val held = ByteArray(TAG_LENGTH)
        private var heldLength = 0
        private var pending: ByteArray = ByteArray(0)
        private var position = 0
        private var finished = false

        private fun loadPending(data: ByteArray?) {
            pending = data ?: ByteArray(0)
            position = 0
        }

        private fun fill(): Boolean {
            while (position >= pending.size) {
                if (finished) return false
                val read = source.read(readBuffer)
                if (read < 0) {
                    finished = true
                    loadPending(cipher.doFinal(held, 0, heldLength))
                    heldLength = 0
                } else if (heldLength + read <= TAG_LENGTH) {
                    System.arraycopy(readBuffer, 0, held, heldLength, read)
                    heldLength += read
                    loadPending(null)
                } else if (heldLength == 0) {
                    System.arraycopy(readBuffer, read - TAG_LENGTH, held, 0, TAG_LENGTH)
                    heldLength = TAG_LENGTH
                    loadPending(cipher.update(readBuffer, 0, read - TAG_LENGTH))
                } else {
                    val combined = ByteArray(heldLength + read)
                    System.arraycopy(held, 0, combined, 0, heldLength)
                    System.arraycopy(readBuffer, 0, combined, heldLength, read)
                    System.arraycopy(combined, combined.size - TAG_LENGTH, held, 0, TAG_LENGTH)
                    heldLength = TAG_LENGTH
                    loadPending(cipher.update(combined, 0, combined.size - TAG_LENGTH))
                }
            }
            return true
        }

        override fun read(): Int = if (!fill()) -1 else pending[position++].toInt() and 0xFF

        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            if (length == 0) return 0
            if (!fill()) return -1
            val available = pending.size - position
            val copySize = if (length < available) length else available
            System.arraycopy(pending, position, buffer, offset, copySize)
            position += copySize
            return copySize
        }

        override fun close() {
            source.close()
        }
    }

    private fun startsWithMagic(stream: BufferedInputStream): Boolean {
        stream.mark(CODEC_MAGIC.length)
        val header = ByteArray(CODEC_MAGIC.length)
        val read = stream.read(header)
        if (read == CODEC_MAGIC.length && String(header, Charsets.ISO_8859_1) == CODEC_MAGIC) {
            // Consumed: the caller reads salt and IV straight after the magic.
            return true
        }
        stream.reset()
        return false
    }

    private fun newCipher(mode: Int, password: String, salt: ByteArray, iv: ByteArray?): Cipher {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        val key = deriveKey(password, salt)
        if (mode == Cipher.ENCRYPT_MODE) {
            cipher.init(mode, key, SecureRandom())
        } else {
            cipher.init(mode, key, GCMParameterSpec(128, iv))
        }
        return cipher
    }

    private fun keyFingerprint(password: String, salt: ByteArray): String =
        deriveKey(password, salt).encoded.take(4).joinToString("") { "%02x".format(it) }

    private fun deriveKey(password: String, salt: ByteArray): SecretKey {
        val spec = PBEKeySpec(password.toCharArray(), salt, PBKDF2_ITERATIONS, 256)
        val factory = runCatching { SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256") }
            .getOrElse { SecretKeyFactory.getInstance("PBKDF2WithHmacSHA1") }
        return SecretKeySpec(factory.generateSecret(spec).encoded, "AES")
    }

    private fun commandKeystoreRemap(options: Map<String, String>) {
        val database = File(requireOption(options, "database"))
        check(database.isFile) { "keystore database does not exist: $database" }
        val oldUid = requireOption(options, "old-uid").toLong()
        val newUid = requireOption(options, "new-uid").toLong()
        // App keys are the rows whose namespace is the uid, on every keystore2 build tested,
        // so the namespace alone identifies them; --domain narrows it when asked.
        val domain = options["domain"]?.toLongOrNull()
        val selection = if (domain == null) "namespace = ?" else "domain = ? AND namespace = ?"
        val selectionArgs = if (domain == null) {
            arrayOf(oldUid.toString())
        } else {
            arrayOf(domain.toString(), oldUid.toString())
        }

        val databaseHandle = SQLiteDatabase.openDatabase(database.path, null, SQLiteDatabase.OPEN_READWRITE)
        try {
            val values = ContentValues().apply { put("namespace", newUid) }
            val rows = runCatching {
                databaseHandle.update("keyentry", values, selection, selectionArgs)
            }.getOrElse { failure ->
                if (failure.message?.contains("no such table") == true) 0 else throw failure
            }
            emitShell("remapped_rows", rows.toString())
        } finally {
            databaseHandle.close()
        }
    }

    // Diagnostic: which AES/GCM call pattern this device's provider actually accepts.
    private fun commandSelfTest(options: Map<String, String>) {
        val password = options["password"]?.ifBlank { null } ?: "pw"
        val salt = ByteArray(SALT_LENGTH).also { SecureRandom().nextBytes(it) }
        val plain = ByteArray(12) { (it + 1).toByte() }
        val tagLength = 16

        val enc = newCipher(Cipher.ENCRYPT_MODE, password, salt, null)
        val iv = enc.iv
        val cipherText = (enc.update(plain) ?: ByteArray(0)) + (enc.doFinal() ?: ByteArray(0))

        emitShell("provider", runCatching { Cipher.getInstance("AES/GCM/NoPadding").provider.name }.getOrDefault("?"))
        emitShell("iv_len", iv.size.toString())
        emitShell("cipher_text_len", cipherText.size.toString())
        emitShell("key_first4", deriveKey(password, salt).encoded.take(4).joinToString("") { "%02x".format(it) })

        fun attempt(label: String, block: () -> ByteArray) {
            val outcome = runCatching(block).fold(
                onSuccess = { if (it.contentEquals(plain)) "ok" else "plaintext-mismatch" },
                onFailure = { "error:${it.javaClass.simpleName}" },
            )
            emitShell(label, outcome)
        }

        attempt("update_all_then_final") {
            val d = newCipher(Cipher.DECRYPT_MODE, password, salt, iv)
            (d.update(cipherText) ?: ByteArray(0)) + (d.doFinal() ?: ByteArray(0))
        }
        attempt("final_only") {
            newCipher(Cipher.DECRYPT_MODE, password, salt, iv).doFinal(cipherText)
        }
        attempt("update_split_final_held") {
            val d = newCipher(Cipher.DECRYPT_MODE, password, salt, iv)
            (d.update(cipherText, 0, cipherText.size - tagLength) ?: ByteArray(0)) +
                (d.doFinal(cipherText, cipherText.size - tagLength, tagLength) ?: ByteArray(0))
        }
        attempt("update_split_final_none") {
            val d = newCipher(Cipher.DECRYPT_MODE, password, salt, iv)
            (d.update(cipherText, 0, cipherText.size - tagLength) ?: ByteArray(0)) +
                (d.doFinal() ?: ByteArray(0))
        }

        emitShell("zstd_lib", ensureZstdLibrary())
        emitShell("zstd", runCatching {
            val sample = "zstd-jni selftest".repeat(64).toByteArray()
            val packed = com.github.luben.zstd.Zstd.compress(sample)
            val unpacked = com.github.luben.zstd.Zstd.decompress(packed, sample.size)
            if (unpacked.contentEquals(sample)) "ok" else "mismatch"
        }.getOrElse { failure -> "error:${failure.javaClass.simpleName}:${failure.message}" })

        emitShell("keystore_merge", runCatching { selfTestKeystoreMerge() }
            .getOrElse { failure -> "error:${failure.javaClass.simpleName}:${failure.message}" })
    }

    // Builds two databases using the real keystore2 table layout and checks that merging one
    // namespace leaves the other app's rows alone, drops the stale rows and carries every child row
    // (blob, metadata, parameters, grant) along with its key under fresh ids.
    private fun selfTestKeystoreMerge(): String {
        val temporary = File(System.getProperty("java.io.tmpdir") ?: "/data/local/tmp")
        val directory = if (temporary.isDirectory || temporary.mkdirs()) temporary else File("/data/local/tmp")
        val live = File(directory, "zek.merge.live.sqlite")
        val snapshot = File(directory, "zek.merge.snap.sqlite")
        live.delete()
        snapshot.delete()

        fun createDatabase(file: File) {
            SQLiteDatabase.openOrCreateDatabase(file, null).use { handle ->
                handle.execSQL(
                    "create table keyentry (id INTEGER UNIQUE, key_type INTEGER, domain INTEGER, " +
                        "namespace INTEGER, alias BLOB, state INTEGER, km_uuid BLOB)",
                )
                handle.execSQL(
                    "create table blobentry (id INTEGER PRIMARY KEY, subcomponent_type INTEGER, " +
                        "keyentryid INTEGER, blob BLOB, state INTEGER DEFAULT 0)",
                )
                handle.execSQL("create table blobmetadata (id INTEGER PRIMARY KEY, blobentryid INTEGER, tag INTEGER, data ANY)")
                handle.execSQL("create table keyparameter (keyentryid INTEGER, tag INTEGER, data ANY, security_level INTEGER)")
                handle.execSQL("create table keymetadata (keyentryid INTEGER, tag INTEGER, data ANY)")
                handle.execSQL("create table grant (id INTEGER UNIQUE, grantee INTEGER, keyentryid INTEGER, access_vector INTEGER)")
            }
        }
        createDatabase(live)
        createDatabase(snapshot)

        SQLiteDatabase.openDatabase(live.path, null, SQLiteDatabase.OPEN_READWRITE).use { handle ->
            handle.execSQL("insert into keyentry (id, key_type, domain, namespace, alias, state) values (11, 3, 0, 9999, 'other_key', 1)")
            handle.execSQL("insert into blobentry (id, subcomponent_type, keyentryid, blob) values (5, 1, 11, x'0102')")
            handle.execSQL("insert into keyentry (id, key_type, domain, namespace, alias, state) values (22, 3, 0, 1002, 'stale_key', 1)")
            handle.execSQL("insert into blobentry (id, subcomponent_type, keyentryid, blob) values (6, 1, 22, x'0c0d')")
        }
        SQLiteDatabase.openDatabase(snapshot.path, null, SQLiteDatabase.OPEN_READWRITE).use { handle ->
            // Deliberately reuses id 11: a snapshot id must not overwrite another app's live row.
            handle.execSQL("insert into keyentry (id, key_type, domain, namespace, alias, state, km_uuid) values (11, 3, 0, 1001, 'restored_key', 2, x'aa')")
            handle.execSQL("insert into blobentry (id, subcomponent_type, keyentryid, blob) values (9, 1, 11, x'beef')")
            handle.execSQL("insert into blobmetadata (id, blobentryid, tag, data) values (4, 9, 7, x'77')")
            handle.execSQL("insert into keyparameter (keyentryid, tag, data, security_level) values (11, 1, x'01', 3)")
            handle.execSQL("insert into grant (id, grantee, keyentryid, access_vector) values (3, 1001, 11, 3)")
        }

        val result = mergeKeystoreNamespace(live, snapshot, 1001L, 1002L)

        // A keystore1 source or target (Android 9 and older, and some vendor builds) must be named as
        // such instead of looking like an empty merge, and must never delete the live app's rows - the
        // read below re-checks that, because these runs happen before it.
        val v1SnapshotFile = File(directory, "zek.merge.snap-v1.sqlite")
        val v1LiveFile = File(directory, "zek.merge.live-v1.sqlite")
        v1SnapshotFile.delete()
        v1LiveFile.delete()
        for (file in listOf(v1SnapshotFile, v1LiveFile)) {
            SQLiteDatabase.openOrCreateDatabase(file, null).use { handle ->
                handle.execSQL("create table version (id INTEGER UNIQUE, version INTEGER)")
            }
        }
        val snapshotV1 = mergeKeystoreNamespace(live, v1SnapshotFile, 1001L, 1002L)
        val targetV1 = mergeKeystoreNamespace(v1LiveFile, snapshot, 1001L, 1002L)
        val bothV1 = mergeKeystoreNamespace(v1LiveFile, v1SnapshotFile, 1001L, 1002L)

        SQLiteDatabase.openDatabase(live.path, null, SQLiteDatabase.OPEN_READONLY).use { handle ->
            val rows = StringBuilder()
            handle.rawQuery(
                "select k.alias, k.namespace, b.blob from keyentry as k " +
                    "left join blobentry as b on b.keyentryid = k.id order by k.alias",
                null,
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val blobHex = cursor.getBlob(2)?.joinToString("") { "%02x".format(it) } ?: "-"
                    rows.append("${cursor.getString(0)}/${cursor.getLong(1)}/$blobHex ")
                }
            }
            val counts = handle.rawQuery(
                "select (select count(*) from keyentry), (select count(*) from blobentry), " +
                    "(select count(*) from blobmetadata), (select count(*) from keyparameter), " +
                    "(select count(*) from grant), (select grantee from grant limit 1)",
                null,
            ).use { cursor ->
                if (!cursor.moveToFirst()) return@use "?"
                (0..4).joinToString("/") { cursor.getLong(it).toString() } + "/grantee=" + cursor.getString(5)
            }

            val expectedKeys = "other_key/9999/0102 restored_key/1002/beef "
            val expectedCounts = "2/2/1/1/1/grantee=1002"
            val outcome = when {
                rows.toString() != expectedKeys -> "mismatch-keys:$rows"
                counts != expectedCounts -> "mismatch-children:$counts"
                result.deleted != 1 || result.keys != 1 || result.dependants != 4 ->
                    "mismatch-counts deleted=${result.deleted} keys=${result.keys} dependants=${result.dependants}"
                result.schema != "ok" -> "mismatch-schema=${result.schema}"
                snapshotV1.schema != "snapshot-v1" -> "mismatch-schema snapshot=${snapshotV1.schema}"
                targetV1.schema != "target-v1" -> "mismatch-schema target=${targetV1.schema}"
                bothV1.schema != "both-v1" -> "mismatch-schema both=${bothV1.schema}"
                snapshotV1.keys != 0 || targetV1.keys != 0 || bothV1.keys != 0 ->
                    "mismatch-v1-keys snapshot=${snapshotV1.keys} target=${targetV1.keys} both=${bothV1.keys}"
                else -> "ok"
            }
            return "$outcome deleted=${result.deleted} keys=${result.keys} dependants=${result.dependants}"
        }
    }

    private fun commandKeystoreMerge(options: Map<String, String>) {
        val live = File(requireOption(options, "database"))
        val snapshot = File(requireOption(options, "snapshot-database"))
        check(live.isFile) { "keystore database does not exist: $live" }
        check(snapshot.isFile) { "snapshot keystore database does not exist: $snapshot" }
        val oldUid = requireOption(options, "old-uid").toLong()
        val newUid = requireOption(options, "new-uid").toLong()

        val result = mergeKeystoreNamespace(live, snapshot, oldUid, newUid)
        emitShell("deleted_keys", result.deleted.toString())
        emitShell("merged_keys", result.keys.toString())
        emitShell("merged_dependants", result.dependants.toString())
        emitShell("snapshot_keys", result.snapshotKeys.toString())
        emitShell("live_keys", result.liveKeys.toString())
        emitShell("keystore_schema", result.schema)
    }

    private data class KeystoreMergeResult(
        val deleted: Int,
        val keys: Int,
        val dependants: Int,
        val schema: String = "ok",
        val snapshotKeys: Int = 0,
        val liveKeys: Int = 0,
    )

    private data class KeystoreCopy(val rows: Int, val ids: Map<Long, Long>)

    // /data/misc/keystore/persistent.sqlite is shared by every app, so restoring one app has to replace
    // only that app's rows. A keystore2 key spans several tables (keyentry plus blobentry, blobmetadata,
    // keyparameter, keymetadata and grant), so the whole set travels together under fresh ids and
    // nothing else in the database is touched.
    private fun mergeKeystoreNamespace(
        live: File,
        snapshot: File,
        oldUid: Long,
        newUid: Long,
    ): KeystoreMergeResult {
        val handle = SQLiteDatabase.openDatabase(live.path, null, SQLiteDatabase.OPEN_READWRITE)
        try {
            handle.execSQL("ATTACH DATABASE '${snapshot.path.replace("'", "''")}' AS snap")
            try {
                // Both sides are checked before anything is deleted: keystore1 (Android 9 and older, and
                // some vendor builds) has no keyentry table at all, and which side lacks it decides what
                // the tool can honestly promise. Nothing is removed when the rows cannot be carried.
                val targetColumns = tableColumns(handle, "main", "keyentry")
                val snapshotColumns = tableColumns(handle, "snap", "keyentry")
                val targetIsKeystore2 = targetColumns.contains("namespace")
                val snapshotIsKeystore2 = snapshotColumns.contains("namespace")
                if (!targetIsKeystore2 || !snapshotIsKeystore2) {
                    val schema = when {
                        !targetIsKeystore2 && !snapshotIsKeystore2 -> "both-v1"
                        !targetIsKeystore2 -> "target-v1"
                        else -> "snapshot-v1"
                    }
                    return KeystoreMergeResult(0, 0, 0, schema)
                }
                val keyColumns = targetColumns.intersect(snapshotColumns)

                // A key spans five child tables, so a merge is thousands of row statements. Without a
                // transaction each one commits by itself; measured on a phone, one app's 5 keys and
                // 1428 related rows took about 4 seconds, and a single transaction brings that down to
                // the time the rows themselves take.
                handle.beginTransaction()
                return try {
                    val deleted = deleteKeystoreNamespace(handle, newUid)
                    val keys = copyKeystoreKeys(handle, oldUid, newUid, keyColumns)
                    var dependants = 0
                    for ((oldEntry, newEntry) in keys.ids) {
                        val blobs = copyRelatedRows(handle, "blobentry", "keyentryid", oldEntry, newEntry, oldUid, newUid)
                        dependants += blobs.rows
                        for ((oldBlob, newBlob) in blobs.ids) {
                            dependants += copyRelatedRows(handle, "blobmetadata", "blobentryid", oldBlob, newBlob, oldUid, newUid).rows
                        }
                        for (table in dependentTables(handle, "keyentryid") - "blobentry") {
                            dependants += copyRelatedRows(handle, table, "keyentryid", oldEntry, newEntry, oldUid, newUid).rows
                        }
                    }
                    val snapshotKeys = countKeystoreKeys(handle, "snap", oldUid)
                    val liveKeys = countKeystoreKeys(handle, "main", newUid)
                    handle.setTransactionSuccessful()
                    KeystoreMergeResult(deleted, keys.rows, dependants, "ok", snapshotKeys, liveKeys)
                } finally {
                    handle.endTransaction()
                }
            } finally {
                runCatching { handle.execSQL("DETACH DATABASE snap") }
            }
        } finally {
            handle.close()
        }
    }

    // Counts one namespace's keys in one of the attached databases, so the caller can report how many
    // keys the snapshot held and how many this device holds after the merge without a second query pass.
    private fun countKeystoreKeys(handle: SQLiteDatabase, schema: String, uid: Long): Int =
        runCatching {
            handle.rawQuery(
                "select count(*) from $schema.keyentry where namespace = ?",
                arrayOf(uid.toString()),
            ).use { cursor -> if (cursor.moveToFirst()) cursor.getInt(0) else 0 }
        }.getOrDefault(0)

    // Drops one namespace's key rows and everything hanging off them; the child tables have to go
    // first because their delete clauses look the key ids up in keyentry.
    private fun deleteKeystoreNamespace(handle: SQLiteDatabase, uid: Long): Int {
        val ownedKeys = "(select id from main.keyentry where namespace = ?)"
        for (table in dependentTables(handle, "blobentryid")) {
            runCatching {
                handle.execSQL(
                    "delete from main.$table where blobentryid in " +
                        "(select id from main.blobentry where keyentryid in $ownedKeys)",
                    arrayOf(uid.toString()),
                )
            }
        }
        for (table in dependentTables(handle, "keyentryid")) {
            runCatching { handle.execSQL("delete from main.$table where keyentryid in $ownedKeys", arrayOf(uid.toString())) }
        }
        return runCatching {
            handle.delete("main.keyentry", "namespace = ?", arrayOf(uid.toString()))
        }.getOrDefault(0)
    }

    private fun copyKeystoreKeys(
        handle: SQLiteDatabase,
        oldUid: Long,
        newUid: Long,
        keyColumns: Set<String>,
    ): KeystoreCopy {
        val columns = keyColumns.toList().sorted()
        val statement = handle.compileStatement(
            "insert into main.keyentry (${columns.joinToString(", ")}) " +
                "values (${columns.joinToString(", ") { "?" }})",
        )
        var nextId = nextRowId(handle, "main", "keyentry")
        val mapping = LinkedHashMap<Long, Long>()
        var copied = 0

        handle.rawQuery(
            "select ${columns.joinToString(", ")} from snap.keyentry where namespace = ?",
            arrayOf(oldUid.toString()),
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val oldId = readLong(cursor, columns.indexOf("id"))
                val entryId = nextId
                nextId += 1
                columns.forEachIndexed { index, column ->
                    when (column) {
                        "id" -> statement.bindLong(index + 1, entryId)
                        "namespace" -> statement.bindLong(index + 1, newUid)
                        else -> bindCursorValue(statement, index + 1, cursor, columns.indexOf(column))
                    }
                }
                statement.executeUpdateDelete()
                copied += 1
                if (oldId != null) mapping[oldId] = entryId
            }
        }
        return KeystoreCopy(copied, mapping)
    }

    // Copies the rows of one child table that belong to a single parent row, re-pointing the foreign
    // key and taking a fresh primary key when the table has an id column.
    private fun copyRelatedRows(
        handle: SQLiteDatabase,
        table: String,
        foreignKey: String,
        sourceId: Long,
        targetId: Long,
        oldUid: Long,
        newUid: Long,
    ): KeystoreCopy {
        val columns = tableColumns(handle, "main", table).intersect(tableColumns(handle, "snap", table))
        if (columns.isEmpty() || !columns.contains(foreignKey)) return KeystoreCopy(0, emptyMap())
        val ordered = columns.toList().sorted()
        val hasId = ordered.contains("id")

        val statement = handle.compileStatement(
            "insert into main.$table (${ordered.joinToString(", ")}) " +
                "values (${ordered.joinToString(", ") { "?" }})",
        )
        var nextId = nextRowId(handle, "main", table)
        val mapping = LinkedHashMap<Long, Long>()
        var copied = 0

        handle.rawQuery(
            "select ${ordered.joinToString(", ")} from snap.$table where $foreignKey = ?",
            arrayOf(sourceId.toString()),
        ).use { cursor ->
            while (cursor.moveToNext()) {
                val oldId = if (hasId) readLong(cursor, ordered.indexOf("id")) else null
                val rowId = nextId
                nextId += 1
                ordered.forEachIndexed { index, column ->
                    when {
                        column == "id" -> statement.bindLong(index + 1, rowId)
                        column == foreignKey -> statement.bindLong(index + 1, targetId)
                        column == "grantee" -> {
                            val grantee = readLong(cursor, ordered.indexOf(column))
                            statement.bindLong(index + 1, if (grantee == null || grantee == oldUid) newUid else grantee)
                        }
                        else -> bindCursorValue(statement, index + 1, cursor, ordered.indexOf(column))
                    }
                }
                statement.executeUpdateDelete()
                copied += 1
                if (oldId != null) mapping[oldId] = rowId
            }
        }
        return KeystoreCopy(copied, mapping)
    }

    private fun dependentTables(handle: SQLiteDatabase, foreignKey: String): Set<String> {
        val tables = LinkedHashSet<String>()
        runCatching {
            handle.rawQuery(
                "select name from main.sqlite_master where type = 'table'",
                null,
            ).use { cursor ->
                while (cursor.moveToNext()) {
                    val table = cursor.getString(0) ?: continue
                    if (tableColumns(handle, "main", table).contains(foreignKey) &&
                        tableColumns(handle, "snap", table).contains(foreignKey)
                    ) {
                        tables.add(table)
                    }
                }
            }
        }
        return tables
    }

    private fun nextRowId(handle: SQLiteDatabase, schema: String, table: String): Long {
        return runCatching {
            handle.rawQuery("select ifnull(max(id), 0) from $schema.$table", null)
                .use { cursor -> if (cursor.moveToFirst()) cursor.getLong(0) + 1L else 1L }
        }.getOrDefault(1L)
    }

    private fun readLong(cursor: Cursor, columnIndex: Int): Long? {
        if (columnIndex < 0 || cursor.isNull(columnIndex)) return null
        return cursor.getLong(columnIndex)
    }

    private fun bindCursorValue(statement: android.database.sqlite.SQLiteStatement, index: Int, cursor: Cursor, columnIndex: Int) {
        if (columnIndex < 0) {
            statement.bindNull(index)
            return
        }
        when (cursor.getType(columnIndex)) {
            Cursor.FIELD_TYPE_INTEGER -> statement.bindLong(index, cursor.getLong(columnIndex))
            Cursor.FIELD_TYPE_FLOAT -> statement.bindDouble(index, cursor.getDouble(columnIndex))
            Cursor.FIELD_TYPE_STRING -> statement.bindString(index, cursor.getString(columnIndex))
            Cursor.FIELD_TYPE_BLOB -> statement.bindBlob(index, cursor.getBlob(columnIndex))
            else -> statement.bindNull(index)
        }
    }

    private fun tableColumns(handle: SQLiteDatabase, schema: String, table: String): Set<String> {
        val columns = LinkedHashSet<String>()
        runCatching {
            handle.rawQuery("pragma $schema.table_info($table)", null).use { cursor ->
                while (cursor.moveToNext()) {
                    cursor.getString(1)?.let { columns.add(it) }
                }
            }
        }
        return columns
    }

    // A bare app_process registers no keystore provider at all, and on recent Android the keystore2
    // provider lists no Cipher service even though its AES/GCM SPI class exists in the framework.
    // Fixing up both is what lets the tool use an app's own hardware key instead of only copying
    // files around. Older releases use the pre-keystore2 provider, which does declare the service.
    private fun keystoreCipherProvider(): java.security.Provider? {
        val provider = KEYSTORE_PROVIDER_CLASSES.firstNotNullOfOrNull { className ->
            runCatching {
                val type = Class.forName(className)
                val constructor = type.getDeclaredConstructor()
                constructor.isAccessible = true
                constructor.newInstance() as java.security.Provider
            }.getOrNull()
        }

        if (provider == null) {
            emitShell("keystore_provider", "unavailable")
            emitShell("keystore_provider_detail", KEYSTORE_PROVIDER_CLASSES.joinToString("|"))
            return null
        }

        if (runCatching { provider.getService("Cipher", "AES/GCM/NoPadding") }.getOrNull() == null) {
            val spi = KEYSTORE_GCM_SPI_CLASSES.firstOrNull { className ->
                runCatching { Class.forName(className) }.isSuccess
            }

            if (spi == null) {
                emitShell("keystore_provider", "no-cipher-service")
                emitShell("keystore_provider_detail", provider.name)
                emitShell(
                    "keystore_cipher_algorithms",
                    runCatching { provider.services.joinToString("|") { "${it.type} ${it.algorithm}" } }.getOrDefault(""),
                )
                return null
            }

            provider.put("Cipher.AES/GCM/NoPadding", spi)
            provider.put("Cipher.AES/GCM/NoPadding SupportedKeyClasses", "java.security.Key")
        }

        emitShell("keystore_provider", provider.name)
        Security.insertProviderAt(provider, 1)
        return provider
    }

    // AndroidKeyStore scopes a key to the calling uid, so the process has to become the app before the
    // key is looked up and stay that way for every crypto call that follows.
    private fun runAsAppUid(uid: Int?) {
        if (uid == null) return
        runCatching { android.system.Os.setegid(uid) }
        runCatching { android.system.Os.seteuid(uid) }
    }

    // A bare app_process has no Application object, and releases before keystore2 refuse to hand out
    // an AndroidKeyStore without one. Attaching a minimal Application is enough: the keystore call
    // itself only needs the calling uid.
    private fun attachStubApplication(): Boolean = runCatching {
        if (Looper.myLooper() == null) Looper.prepare()

        val activityThreadClass = Class.forName("android.app.ActivityThread")
        val activityThread = activityThreadClass.getMethod("systemMain").invoke(null) ?: return false
        val systemContext = activityThreadClass.getMethod("getSystemContext").invoke(activityThread) as? Context
            ?: return false

        val field = activityThreadClass.getDeclaredField("mInitialApplication")
        field.isAccessible = true

        val application = android.app.Application()
        ContextWrapper::class.java
            .getDeclaredMethod("attachBaseContext", Context::class.java)
            .apply { isAccessible = true }
            .invoke(application, systemContext)

        field.set(activityThread, application)
        true
    }.getOrDefault(false)

    private fun keystoreSecretKey(alias: String): java.security.Key? {
        val keyStore = runCatching {
            KeyStore.getInstance("AndroidKeyStore").also { it.load(null) }
        }.recoverCatching {
            attachStubApplication()
            KeyStore.getInstance("AndroidKeyStore").also { it.load(null) }
        }.getOrElse { failure ->
            emitShell("key_store", "unavailable")
            emitShell("key_store_detail", failure.message ?: failure.javaClass.simpleName)
            return null
        }

        return runCatching { keyStore.getKey(alias, CharArray(0)) }.getOrElse { failure ->
            emitShell("key_state", "error")
            emitShell("key_detail", failure.message ?: failure.javaClass.simpleName)
            null
        } ?: run {
            emitShell("key_state", "missing")
            null
        }
    }

    private fun readVarint(bytes: ByteArray, index: Int): Pair<Long, Int>? {
        var cursor = index
        var result = 0L
        var shift = 0
        while (cursor < bytes.size) {
            val current = bytes[cursor].toInt() and 0xFF
            result = result or ((current and 0x7F).toLong() shl shift)
            cursor += 1
            if (current and 0x80 == 0) return Pair(result, cursor)
            shift += 7
            if (shift > 63) return null
        }
        return null
    }

    // Length-delimited fields of a single protobuf message. The wrapped key material is located by
    // scanning rather than by trusting a field number, because Tink and androidx have moved it.
    private fun protobufLengthDelimited(bytes: ByteArray, start: Int, end: Int): List<Pair<Int, Int>> {
        val fields = mutableListOf<Pair<Int, Int>>()
        var index = start
        while (index in 0 until end) {
            val tag = readVarint(bytes, index) ?: return fields
            index = tag.second
            when ((tag.first and 0x07).toInt()) {
                0 -> {
                    val value = readVarint(bytes, index) ?: return fields
                    index = value.second
                }
                1 -> index += 8
                2 -> {
                    val length = readVarint(bytes, index) ?: return fields
                    val contentStart = length.second
                    val contentLength = length.first.toInt()
                    if (contentStart < 0 || contentStart + contentLength > bytes.size) return fields
                    fields.add(Pair(contentStart, contentLength))
                    index = contentStart + contentLength
                }
                5 -> index += 4
                else -> return fields
            }
        }
        return fields
    }

    private fun decodeKeysetBlob(encoded: String): ByteArray? {
        if (encoded.isEmpty()) return null
        if (encoded.length % 2 == 0 && encoded.matches(Regex("^[0-9a-fA-F]+$"))) {
            return encoded.chunked(2).map { Integer.parseInt(it, 16).toByte() }.toByteArray()
        }
        return runCatching { android.util.Base64.decode(encoded, android.util.Base64.DEFAULT) }.getOrNull()
    }

    // androidx protects the Tink key with the app's keystore key and prefixes the AES/GCM nonce. A
    // candidate range only counts when the GCM tag verifies, so a wrong guess cannot look like success.
    private fun unwrapKeystoreBlob(key: java.security.Key, bytes: ByteArray): ByteArray? {
        if (bytes.size < GCM_IV_LENGTH + GCM_TAG_LENGTH) return null
        return runCatching {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(
                Cipher.DECRYPT_MODE,
                key,
                javax.crypto.spec.GCMParameterSpec(128, bytes.copyOfRange(0, GCM_IV_LENGTH)),
            )
            cipher.doFinal(bytes.copyOfRange(GCM_IV_LENGTH, bytes.size))
        }.getOrNull()
    }

    private class KeysetEntry(
        val label: String,
        val encoded: String,
        val bytes: ByteArray,
        val offset: Int,
        val wrappedLength: Int,
        val plain: ByteArray,
    )

    // Outer fields before nested ones: the wrapped key material sits at the top level in the files
    // measured on both apps, and this ordering keeps the search predictable.
    private fun keysetCandidates(bytes: ByteArray): List<Pair<Int, Int>> {
        val candidates = mutableListOf<Pair<Int, Int>>()
        protobufLengthDelimited(bytes, 0, bytes.size).forEach { (offset, length) ->
            candidates.add(Pair(offset, length))
            protobufLengthDelimited(bytes, offset, offset + length).forEach { nested -> candidates.add(nested) }
        }
        return candidates
    }

    private fun isHexBlob(encoded: String) = encoded.length % 2 == 0 && encoded.matches(Regex("^[0-9a-fA-F]+$"))

    private fun encodeBlob(bytes: ByteArray, hex: Boolean): String =
        if (hex) bytes.joinToString("") { "%02x".format(it) }
        else android.util.Base64.encodeToString(bytes, android.util.Base64.NO_WRAP)

    // androidx keeps the AES/GCM nonce in front of the ciphertext, so a nonce produced by an encrypt
    // call has to be written back ahead of it for the app to read the result.
    private fun wrapKeystoreBlob(key: java.security.Key, plain: ByteArray): ByteArray? = runCatching {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.iv + cipher.doFinal(plain)
    }.getOrNull()

    // Aliases stored for one uid. Keystore2 keeps one row per alias in persistent.sqlite; older
    // releases keep one file per key under user-N. Enumerating both is what keeps the feature
    // generic: no app needs a hard-coded master-key name.
    private fun keystoreAliases(database: File, uid: Long, userId: Int): List<String> {
        if (!database.isFile) return listOf()

        val handle = runCatching {
            SQLiteDatabase.openDatabase(database.path, null, SQLiteDatabase.OPEN_READONLY)
        }.getOrNull() ?: return listOf()

        val aliases = mutableListOf<String>()
        try {
            val cursor = runCatching {
                handle.rawQuery("select alias from keyentry where namespace = ? order by id", arrayOf(uid.toString()))
            }.getOrNull()

            cursor?.use {
                while (it.moveToNext()) {
                    val alias = it.getString(0)
                    if (!alias.isNullOrEmpty()) aliases.add(alias)
                }
            }
        } finally {
            handle.close()
        }

        if (aliases.isNotEmpty()) return aliases

        val userDirectory = File(database.parentFile, "user_$userId")
        val prefix = "${uid}_USRPKEY_"
        return runCatching {
            userDirectory.listFiles()?.mapNotNull { entry ->
                if (entry.name.startsWith(prefix)) entry.name.substring(prefix.length) else null
            }?.sorted() ?: listOf()
        }.getOrDefault(listOf())
    }

    private fun parseKeysets(text: String, key: java.security.Key): List<KeysetEntry> {
        val found = mutableListOf<KeysetEntry>()
        for ((label, marker) in ANDROIDX_PREFS_MARKERS) {
            val encoded = Regex("<string name=\"$marker\">([^<]*)</string>").find(text)?.groupValues?.getOrNull(1)
            if (encoded.isNullOrEmpty()) continue

            val bytes = decodeKeysetBlob(encoded) ?: continue
            for ((offset, length) in keysetCandidates(bytes)) {
                if (length < GCM_IV_LENGTH + GCM_TAG_LENGTH) continue
                val plain = unwrapKeystoreBlob(key, bytes.copyOfRange(offset, offset + length)) ?: continue
                found.add(KeysetEntry(label, encoded, bytes, offset, length, plain))
                break
            }
        }
        return found
    }

    // Reads one androidx security-crypto preferences file and unwraps the keys that protect it with the
    // app's own hardware key. With --wrap-from it re-wraps them under the key of the device doing the
    // restore, so the app reads the values it already has instead of starting at its sign-in screen.
    // A freshly restored app may never have run, so the target can be missing the master key entirely.
    // Generating it with the alias recorded at backup time is what lets the re-wrap happen before the
    // app has ever started.
    private fun generateKeystoreKey(alias: String): java.security.Key? = runCatching {
        val generator = KeyGenerator.getInstance("AES")
        val spec = android.security.keystore.KeyGenParameterSpec.Builder(
            alias,
            android.security.keystore.KeyProperties.PURPOSE_ENCRYPT or
                android.security.keystore.KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(android.security.keystore.KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(android.security.keystore.KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()

        generator.init(spec)
        generator.generateKey()
    }.getOrElse { failure ->
        emitShell("key_generate", "failed")
        emitShell("key_generate_detail", failure.message ?: failure.javaClass.simpleName)
        null
    }

    // A keystore row merged from a snapshot is only a handle: the bytes behind it were produced by the
    // source device's trusted hardware, and the failure only appears when a cipher is started with it.
    // Trying a tiny encryption is what tells a usable local key from a foreign blob.
    private fun keyUsable(key: java.security.Key): Boolean = runCatching {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.doFinal("zek-probe".toByteArray(Charsets.UTF_8))
        true
    }.getOrDefault(false)

    private fun deleteKeystoreEntry(alias: String) {
        runCatching {
            KeyStore.getInstance("AndroidKeyStore").also { it.load(null) }.deleteEntry(alias)
        }
    }

    private fun commandKeystorePrefs(options: Map<String, String>) {
        val fileSpecs = options["files"]?.split('|')?.filter { it.isNotBlank() }
            ?: listOf(requireOption(options, "file"))
        // The output format follows the flag used, not the file count: --files
        // always answers with per-file suffixes so a caller can map answers to
        // files even when a batch holds a single entry.
        val batch = options.containsKey("files")
        val uid = options["uid"]?.toIntOrNull()

        // The files are read before the uid drop: root can always read them, and after the drop any
        // write lands with the app owning its own preferences file.
        val texts = ArrayList<String?>()
        fileSpecs.forEachIndexed { index, spec ->
            val text = runCatching { File(spec).readText(Charsets.UTF_8) }.fold(
                onSuccess = { it },
                onFailure = { failure ->
                    emitShell(prefsKey(batch, index, "prefs_state"), "unreadable")
                    emitShell(prefsKey(batch, index, "prefs_detail"), failure.message ?: failure.javaClass.simpleName)
                    null
                },
            )
            texts.add(text)
        }

        // The shared keystore database belongs to the system, so the alias list has to be read while
        // still root; the uid drop that follows is only what makes the key itself reachable.
        val aliases = options["alias"]?.let { listOf(it) } ?: run {
            val database = options["database"] ?: "/data/misc/keystore/persistent.sqlite"
            keystoreAliases(File(database), uid?.toLong() ?: -1L, options["user"]?.toIntOrNull() ?: 0)
        }

        runAsAppUid(uid)
        if (keystoreCipherProvider() == null) return

        fileSpecs.forEachIndexed { index, spec ->
            val text = texts[index] ?: return@forEachIndexed
            prefsProcessFile(File(spec), text, aliases, options, batch, index)
        }
    }

    // Batch output carries a 1-based per-file suffix so one answer speaks for a
    // whole directory; single-file output keeps the bare keys.
    private fun prefsKey(batch: Boolean, index: Int, base: String): String =
        if (batch) "${base}_${index + 1}" else base

    private fun prefsProcessFile(
        path: File,
        text: String,
        aliases: List<String>,
        options: Map<String, String>,
        batch: Boolean,
        index: Int,
    ) {
        fun pref(base: String): String = if (batch) "${base}_${index + 1}" else base
        fun sidecarIn(dir: String): File = File(dir, path.path.replace('/', '_') + ".txt")

        var entries = listOf<KeysetEntry>()
        var usedAlias = ""
        for (alias in aliases) {
            val key = keystoreSecretKey(alias) ?: continue
            val found = parseKeysets(text, key)
            if (found.size > entries.size) {
                entries = found
                usedAlias = alias
            }
            if (found.size == ANDROIDX_PREFS_MARKERS.size) break
        }

        // Re-wrap mode needs no working key for the file in front of it: the key material recorded on
        // the source device is written back under this device's key, which on a freshly installed app
        // has to be created under the recorded alias first. In batch mode the sidecar is found by the
        // naming convention the tool writes it under: the file path with its slashes turned into
        // underscores.
        val wrapSource = options["wrap-from"]?.let { File(it) }
            ?: options["wrap-from-dir"]?.let { sidecarIn(it) }
        wrapSource?.let { source ->
            val wanted = runCatching {
                source.readLines().mapNotNull { line ->
                    val parts = line.split("=", limit = 2)
                    if (parts.size == 2) parts[0] to parts[1] else null
                }.toMap()
            }.getOrElse { failure ->
                emitShell(pref("wrap_state"), "sidecar-unreadable")
                emitShell(pref("wrap_detail"), failure.message ?: failure.javaClass.simpleName)
                return
            }

            // The alias recorded at backup time names the key the app will look for on the target.
            val alias = options["alias"] ?: wanted["alias"] ?: usedAlias
            var key = keystoreSecretKey(alias)
            if (key != null && !keyUsable(key)) {
                // The row exists but its blob belongs to the device that made it. Replacing it with a
                // fresh key from this device is what lets the re-wrap happen at all, and a local key is
                // the only kind the app can use after the move.
                emitShell(pref("wrap_key"), "replaced-foreign")
                deleteKeystoreEntry(alias)
                key = generateKeystoreKey(alias)
            } else if (key == null) {
                key = generateKeystoreKey(alias)
            }
            if (key == null) {
                emitShell(pref("wrap_state"), "no-key")
                return
            }
            emitShell(pref("wrap_alias"), alias)

            var rewritten = text
            var replaced = 0
            for ((label, marker) in ANDROIDX_PREFS_MARKERS) {
                val plain = wanted[label] ?: continue
                val plainBytes = runCatching { Base64.getDecoder().decode(plain) }.getOrNull() ?: continue
                val expected = GCM_IV_LENGTH + plainBytes.size + GCM_TAG_LENGTH

                val encoded = Regex("<string name=\"$marker\">([^<]*)</string>").find(rewritten)
                    ?.groupValues?.getOrNull(1)
                if (encoded.isNullOrEmpty()) {
                    emitShell(pref("${label}_wrap"), "absent")
                    continue
                }

                val bytes = decodeKeysetBlob(encoded)
                if (bytes == null) {
                    emitShell(pref("${label}_wrap"), "undecodable")
                    continue
                }

                val located = keysetCandidates(bytes).firstOrNull { it.second == expected }
                if (located == null) {
                    emitShell(pref("${label}_wrap"), "layout-mismatch")
                    continue
                }

                val wrapped = wrapKeystoreBlob(key, plainBytes)
                if (wrapped == null || wrapped.size != expected) {
                    emitShell(pref("${label}_wrap"), "wrap-failed")
                    continue
                }

                val spliced = bytes.copyOf()
                wrapped.copyInto(spliced, located.first, 0, wrapped.size)
                rewritten = rewritten.replace(encoded, encodeBlob(spliced, isHexBlob(encoded)))
                replaced += 1
                emitShell(pref("${label}_wrap"), "rewritten")
            }

            val rewrittenFile = runCatching { path.writeText(rewritten) }
            emitShell(pref("wrap_state"), if (rewrittenFile.isSuccess) "rewrote $replaced keyset(s)" else "write-failed")
            if (rewrittenFile.isFailure) {
                emitShell(pref("wrap_detail"), rewrittenFile.exceptionOrNull()?.message ?: "unknown")
            }
            return
        }

        if (entries.isEmpty()) {
            emitShell(pref("prefs_state"), "no-usable-key")
            emitShell(pref("prefs_aliases"), aliases.size.toString())
            return
        }

        emitShell(pref("prefs_state"), "ok")
        emitShell(pref("prefs_master_key"), usedAlias)
        entries.forEach { entry -> emitShell(pref("${entry.label}_plain_bytes"), entry.plain.size.toString()) }

        val unwrapTarget = options["unwrap-out"]?.let { File(it) }
            ?: options["unwrap-out-dir"]?.let { sidecarIn(it) }
        unwrapTarget?.let { target ->
            val sidecar = buildString {
                appendLine("alias=$usedAlias")
                entries.forEach { entry ->
                    appendLine("${entry.label}=${Base64.getEncoder().encodeToString(entry.plain)}")
                }
            }

            val written = runCatching { target.writeText(sidecar) }
            emitShell(pref("unwrap_out"), if (written.isSuccess) "written" else "failed")
            if (written.isFailure) {
                emitShell(pref("unwrap_out_detail"), written.exceptionOrNull()?.message ?: "unknown")
            }
        }
    }

    private fun commandKeystoreInspect(options: Map<String, String>) {
        val database = File(requireOption(options, "database"))
        val uid = requireOption(options, "uid").toLong()
        check(database.isFile) { "keystore database does not exist: $database" }
        emitKeystoreInspectFields(database, uid)
    }

    // The schema-and-entries answer of keystore-inspect, shared with
    // package-info --with-keystore so one engine start can carry both.
    private fun emitKeystoreInspectFields(database: File, uid: Long) {
        val fields = mutableListOf<Pair<String, String>>()
        val handle = SQLiteDatabase.openDatabase(database.path, null, SQLiteDatabase.OPEN_READONLY)
        try {
            // Which storage format this database uses: keystore2 (Android 10 and newer, one row per
            // alias) or keystore1 (Android 9 and older, one file per key beside the database). The
            // caller decides from this whether key files or rows are the thing to move.
            fields += "keystore_schema" to
                (if (tableColumns(handle, "main", "keyentry").contains("namespace")) "keystore2" else "keystore1")
            val cursor = runCatching {
                handle.rawQuery(
                    "select id, domain, namespace, state, alias from keyentry where namespace = ? order by id",
                    arrayOf(uid.toString()),
                )
            }.getOrElse { failure ->
                if (failure.message?.contains("no such table") == true) null else throw failure
            }
            if (cursor == null) {
                fields += "namespace_count" to "0"
            } else {
                cursor.use {
                    var count = 0
                    while (it.moveToNext()) {
                        count += 1
                        fields += "entry" to "${it.getLong(0)}|${it.getLong(1)}|${it.getLong(2)}|${it.getLong(3)}|${it.getString(4)}"
                    }
                    fields += "namespace_count" to count.toString()
                }
            }
        } finally {
            handle.close()
        }
        fields.forEach { (name, value) -> emitShell(name, value) }
    }

    // Play Protect and some vendor layers hold a sideloaded install behind a
    // confirmation dialog. The engine runs as root, so it can find the dialog's
    // own button and press it instead of waiting for a human: the window focus
    // names the dialog, and a uiautomator dump gives the button's bounds. Only
    // runs while an install session is actually open.
    private fun confirmPlayProtectDialog(): Boolean {
        val focus = runCatching {
            val process = ProcessBuilder("sh", "-c", "dumpsys window 2>/dev/null | grep -m1 mCurrentFocus").start()
            val text = process.inputStream.bufferedReader().readText()
            process.waitFor()
            text
        }.getOrDefault("")
        if (!focus.contains("protectdialogs", ignoreCase = true) &&
            !focus.contains("playprotect", ignoreCase = true)
        ) {
            return false
        }

        val dumpFile = File("/data/local/tmp/zek-play-protect-ui.xml")
        runCatching {
            dumpFile.delete()
            val process = ProcessBuilder("sh", "-c", "uiautomator dump ${dumpFile.absolutePath} >/dev/null 2>&1").start()
            process.waitFor()
        }
        val dump = runCatching { if (dumpFile.isFile) dumpFile.readText() else "" }.getOrDefault("")
        if (dump.isEmpty()) return false

        // The affirmative action first: dismissing the dialog with "Got it" alone
        // can leave the install blocked on some builds.
        val preferred = listOf("install anyway", "got it", "continue", "allow")
        for (chunk in dump.split("<node")) {
            val lower = chunk.lowercase()
            val match = preferred.firstOrNull {
                lower.contains("text=\"$it\"") || lower.contains("content-desc=\"$it\"")
            } ?: continue
            val bounds = Regex("bounds=\"\\[(\\d+),(\\d+)\\]\\[(\\d+),(\\d+)\\]\"").find(chunk)?.destructured ?: continue
            val (x1, y1, x2, y2) = bounds
            val centerX = (x1.toInt() + x2.toInt()) / 2
            val centerY = (y1.toInt() + y2.toInt()) / 2
            runCatching {
                val tap = ProcessBuilder("sh", "-c", "input tap $centerX $centerY").start()
                tap.inputStream.close()
                tap.errorStream.close()
                tap.waitFor()
            }
            emitShell("play_protect_confirmed", match)
            return true
        }
        return false
    }

    // A locked or sleeping screen hides the confirmation dialogs an install can
    // wait on; waking it keeps them visible and confirmable, by the engine or by
    // whoever is holding the phone.
    private fun wakeScreenIfAsleep() {
        val state = runCatching {
            val process = ProcessBuilder("sh", "-c", "dumpsys power 2>/dev/null | grep -m1 mWakefulness=").start()
            val text = process.inputStream.bufferedReader().readText()
            process.waitFor()
            text
        }.getOrDefault("")
        if (state.contains("Asleep")) {
            runCatching {
                val wake = ProcessBuilder("sh", "-c", "input keyevent 224").start()
                wake.inputStream.close()
                wake.waitFor()
            }
        }
    }

    // A session left open by a timed-out or interrupted run holds the package
    // manager's install slot; aborting it up front keeps the next install from
    // waiting behind a session nobody is watching.
    private fun abortStaleInstallSession(packageInstaller: PackageInstaller) {
        val previous = runCatching {
            installSessionStateFile.readText().trim().toInt()
        }.getOrNull() ?: return
        runCatching {
            if (packageInstaller.getSessionInfo(previous) != null) {
                packageInstaller.abandonSession(previous)
            }
        }
        runCatching { installSessionStateFile.delete() }
    }

    private fun commitSession(
        context: Context,
        session: PackageInstaller.Session,
        sessionId: Int,
        packageInstaller: PackageInstaller,
        packageManager: PackageManager,
        packageName: String,
        expectedVersionCode: Long?,
    ) {
        // A headless app_process is not a registered application in ActivityManager, so
        // registering a BroadcastReceiver here can throw SecurityException (observed on
        // Android 11). Handing commit() a PendingIntent but deciding completion by
        // polling the session is one path that works on every Android version.
        val startedAt = System.currentTimeMillis()
        val action = "com.zek.backup.engine.INSTALL_COMMIT.${UUID.randomUUID()}"
        val intent = Intent(action).setPackage(context.packageName)
        val allowUnsafeImplicit = runCatching {
            PendingIntent::class.java.getField("FLAG_ALLOW_UNSAFE_IMPLICIT_INTENT").getInt(null)
        }.getOrDefault(0)
        val pendingIntentFlags =
            PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0 or
                if (Build.VERSION.SDK_INT >= 34) allowUnsafeImplicit else 0
        val statusSender = PendingIntent.getBroadcast(context, action.hashCode(), intent, pendingIntentFlags).intentSender

        session.commit(statusSender)

        var sessionGone = false
        var noteWritten = false
        var nextConfirmAt = startedAt + 4_000L
        var nextWakeAt = startedAt + 5_000L
        while (System.currentTimeMillis() < startedAt + MAX_INSTALL_WAIT_MS) {
            if (runCatching { packageInstaller.getSessionInfo(sessionId) }.getOrNull() == null) {
                sessionGone = true
                break
            }
            if (!noteWritten && System.currentTimeMillis() >= startedAt + INSTALL_WAIT_NOTE_MS) {
                noteWritten = true
                System.err.println(
                    "note: install session $sessionId is still open after ${INSTALL_WAIT_NOTE_MS / 1000}s; " +
                        "on some devices Play Protect or the vendor holds a sideloaded install behind a " +
                        "confirmation dialog - unlock the device and confirm it"
                )
            }
            // Re-checked every few seconds: the dialog can appear late, and a
            // build that first offers only "Got it" may offer "Install anyway"
            // on the next one, which is the press that actually approves.
            if (System.currentTimeMillis() >= nextConfirmAt) {
                nextConfirmAt += 4_000L
                runCatching { confirmPlayProtectDialog() }
            }
            // A sleeping screen hides the confirmation dialogs an install can
            // wait on, so the screen is woken while a session is open.
            if (System.currentTimeMillis() >= nextWakeAt) {
                nextWakeAt += 5_000L
                runCatching { wakeScreenIfAsleep() }
            }
            Thread.sleep(250)
        }
        check(sessionGone) {
            "install session timed out after ${MAX_INSTALL_WAIT_MS / 1000}s and is still open; a Play " +
                "Protect or vendor confirmation dialog may be waiting on the screen, and the next " +
                "install attempt aborts it automatically"
        }
        runCatching { installSessionStateFile.delete() }

        val installed = runCatching { packageManager.getPackageInfo(packageName, 0) }.getOrNull()
            ?: error("install failed for $packageName")
        // Reinstalling an identical APK is a no-op for PackageManager, so lastUpdateTime can
        // stay where it was. Reaching the version that was just written is the real success test.
        val reachedExpected = expectedVersionCode == null ||
            installedVersionCode(installed) == expectedVersionCode
        check(installed.lastUpdateTime >= startedAt || reachedExpected) {
            "install did not update $packageName (installed=${installedVersionCode(installed)}, expected=$expectedVersionCode)"
        }
        emitShell("committed_package_name", installed.packageName)
    }

    private fun installedVersionCode(info: android.content.pm.PackageInfo): Long {
        val longValue = runCatching {
            android.content.pm.PackageInfo::class.java.getMethod("getLongVersionCode").invoke(info) as Long
        }.getOrNull()
        return longValue ?: @Suppress("DEPRECATION") info.versionCode.toLong()
    }

    private fun apkVersionCode(packageManager: PackageManager, apkFile: File): Long? = runCatching {
        val info = packageManager.getPackageArchiveInfo(apkFile.path, 0) ?: return@runCatching null
        installedVersionCode(info)
    }.getOrNull()

    private fun emitShell(name: String, value: String) {
        val escaped = value.replace("'", "'\"'\"'")
        println("$name='$escaped'")
    }

    private fun usage(): String = """
        usage:
          version
          package-info --package PKG [--user N] [--with-keystore] [--keystore-db FILE]
          plan-snapshot --backup-root PATH --package-name PKG [--package-label LABEL] [--version-name NAME] [--version-code CODE] [--profile-id ID] [--source-dir PATH] [--split-source-dirs A|B] [--is-system 0|1] [--permissions P1|P2]
          write-props --output FILE --package-name PKG [--package-label LABEL] [--backup-root PATH] [--version-name NAME] [--version-code CODE] [--profile-id ID] [--app-uid UID] [--source-dir PATH] [--split-source-dirs A|B] [--is-system 0|1] [--backup-date ISO] [--has-apk 0|1] [--has-app-data 0|1] [--has-device-protected 0|1] [--has-keystore 0|1] [--has-external 0|1] [--has-obb 0|1] [--has-media 0|1] [--compression-type TYPE] [--cipher-type TYPE] [--iv-base64 BASE64] [--cpu-arch ABI] [--permissions P1|P2] [--ssaid VALUE] [--installer-package-name PKG] [--size BYTES] [--persistent 0|1] [--note TEXT]
          read-props --input FILE [--backup-root PATH]
          apk-info --apk FILE [--split-apks A|B]
          install-apks --snapshot-dir DIR --package-name PKG [--user-id ID] [--base-apk-name NAME] [--split-apk-names A|B] [--allow-downgrade 0|1] [--package-source store|unspecified|other|local|downloaded] [--installer-package PKG]
          codec --mode compress|decompress --input FILE --output FILE [--format gz|zst|no] [--password PASS] [--level N]
          db-info --file FILE
          wifi-parse --file FILE [--out-json FILE] [--out-sh FILE]
          snapshots-scan --root DIR [--latest-only 0|1]
          versions --packages A|B|C [--user N]
          keystore-remap --database FILE --old-uid N --new-uid N [--domain N]
          keystore-merge --database FILE --snapshot-database FILE --old-uid N --new-uid N
          keystore-inspect --database FILE --uid N
          keystore-prefs (--file FILE | --files F1|F2|...) [--alias NAME] [--database FILE] [--uid N] [--user N] [--unwrap-out FILE | --unwrap-out-dir DIR] [--wrap-from FILE | --wrap-from-dir DIR]
          selftest [--password PASS]

        db-info, snapshots-scan and versions print raw lines instead of key='value' assignments:
          db-info        key='value' assignments (journal_mode, checkpoint, count_<table>, tables, …)
          snapshots-scan package<TAB>snapshot<TAB>state<TAB>version_code<TAB>version_name<TAB>backup_date<TAB>size<TAB>compression<TAB>cipher<TAB>has_apk<TAB>has_data<TAB>has_keystore<TAB>profile_id
          versions       package<TAB>version_code<TAB>version_name<TAB>app_uid
    """.trimIndent()
}
