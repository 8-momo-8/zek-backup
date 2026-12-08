package com.zek.backup.engine.data

import com.zek.backup.engine.Engine
import com.zek.backup.engine.SNAPSHOT_VERSION_CODE
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import timber.log.Timber
import java.time.LocalDateTime
import java.time.format.DateTimeFormatter

/**
 * One snapshot's metadata: the JSON document stored in the
 * `<snapshot>.properties` file next to the snapshot directory.
 *
 * The property names are zek's own; every [SerialName] annotation carries
 * the wire key, which is stable on purpose - older snapshots, `zek inspect`
 * and other tools that read this layout all key off those names. The
 * `backupDate` wire key holds an ISO-8601 local date-time such as
 * `2026-12-08T06:52:23`; `iv` is the AES-GCM initial vector when the
 * archive is encrypted.
 */
@Serializable
data class Snapshot(
    @SerialName("backupVersionCode")
    val schemaVersion: Int = 0,
    val packageName: String,
    @SerialName("packageLabel")
    val label: String,
    @SerialName("versionName")
    val appVersion: String? = "-",
    @SerialName("versionCode")
    val appVersionCode: Int = 0,
    @SerialName("profileId")
    val userId: Int = 0,
    @SerialName("appUid")
    val uid: Int? = null,
    @SerialName("sourceDir")
    val installPath: String? = null,
    @SerialName("splitSourceDirs")
    val splitPaths: Array<String> = arrayOf(),
    @SerialName("isSystem")
    val systemApp: Boolean = false,
    @SerialName("backupDate")
    val takenAt: String,
    @SerialName("hasApk")
    val apkIncluded: Boolean = false,
    @SerialName("hasAppData")
    val dataIncluded: Boolean = false,
    @SerialName("hasDevicesProtectedData")
    val deDataIncluded: Boolean = false,
    @SerialName("hasKeystoreData")
    val keystoreIncluded: Boolean = false,
    @SerialName("hasExternalData")
    val externalIncluded: Boolean = false,
    @SerialName("hasObbData")
    val obbIncluded: Boolean = false,
    @SerialName("hasMediaData")
    val mediaIncluded: Boolean = false,
    @SerialName("compressionType")
    val compression: String? = null,
    @SerialName("cipherType")
    val cipher: String? = null,
    val iv: ByteArray? = byteArrayOf(),
    @SerialName("cpuArch")
    val arch: String?,
    val permissions: List<String> = emptyList(),
    val ssaid: String? = null,
    @SerialName("installerPackageName")
    val installer: String? = null,
    val size: Long = 0,
    val note: String = "",
    val persistent: Boolean = false,
) {

    /** Builds the metadata from the collected facts about an installed app. */
    constructor(
        installedApp: InstalledApp,
        takenAt: LocalDateTime,
        apkIncluded: Boolean,
        dataIncluded: Boolean,
        deDataIncluded: Boolean,
        keystoreIncluded: Boolean,
        externalIncluded: Boolean,
        obbIncluded: Boolean,
        mediaIncluded: Boolean,
        compression: String?,
        cipher: String?,
        iv: ByteArray?,
        arch: String?,
        permissions: List<String>,
        ssaid: String? = null,
        installer: String? = null,
        uid: Int? = null,
        size: Long,
        persistent: Boolean = false,
        note: String = "",
    ) : this(
        schemaVersion = SNAPSHOT_VERSION_CODE,
        packageName = installedApp.packageName,
        label = installedApp.label,
        appVersion = installedApp.appVersion,
        appVersionCode = installedApp.appVersionCode,
        userId = installedApp.userId,
        uid = uid,
        installPath = installedApp.installPath,
        splitPaths = installedApp.splitPaths,
        systemApp = installedApp.systemApp,
        takenAt = takenAt.format(DateTimeFormatter.ISO_LOCAL_DATE_TIME),
        apkIncluded = apkIncluded,
        dataIncluded = dataIncluded,
        deDataIncluded = deDataIncluded,
        keystoreIncluded = keystoreIncluded,
        externalIncluded = externalIncluded,
        obbIncluded = obbIncluded,
        mediaIncluded = mediaIncluded,
        compression = compression,
        cipher = cipher,
        iv = iv,
        arch = arch,
        permissions = permissions.sorted(),
        ssaid = ssaid,
        installer = installer,
        size = size,
        note = note,
        persistent = persistent,
    )

    /** True when the snapshot holds any data bucket; the scan reports it. */
    val holdsData: Boolean
        get() = dataIncluded || externalIncluded || deDataIncluded || keystoreIncluded || mediaIncluded || obbIncluded

    fun encode(): String = Engine.encode(this)

    companion object {

        fun parse(text: String): Snapshot = Engine.decode(text)

        /**
         * Reads a metadata file. Returns null when the file is empty or
         * cannot be parsed; the caller decides whether that is fatal.
         */
        fun read(propertiesFile: DeviceFile): Snapshot? = try {
            val text = propertiesFile.readAll()
            if (text.isEmpty()) {
                null
            } else {
                // Documents from other tools can carry padding inside the
                // permissions array; normalise it here instead of at every
                // consumer.
                parse(text).let { it.copy(permissions = it.permissions.map(String::trim)) }
            }
        } catch (failure: Throwable) {
            Timber.w(failure, "cannot read ${propertiesFile.path}")
            null
        }
    }
}
