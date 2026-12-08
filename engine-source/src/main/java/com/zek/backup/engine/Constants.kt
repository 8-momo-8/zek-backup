package com.zek.backup.engine

import com.zek.backup.engine.data.InstalledApp
import java.time.format.DateTimeFormatter

/**
 * Name of the metadata file a snapshot directory can hold, found by the scan
 * when a snapshot has no sibling properties file. Part of the snapshot
 * layout; keep it stable.
 */
const val SNAPSHOT_PROPS_INDIR = "backup.properties"

/**
 * Snapshot directory names carry the backup moment to the millisecond: they
 * sort like a date and use characters every file system accepts. Part of the
 * snapshot layout; keep the pattern stable.
 */
const val SNAPSHOT_DATE_PATTERN = "yyyy-MM-dd-HH-mm-ss-SSS"

val SNAPSHOT_DATE_FORMATTER: DateTimeFormatter =
    DateTimeFormatter.ofPattern(SNAPSHOT_DATE_PATTERN)

/** Metadata schema version stamped into every snapshot this engine writes. */
val SNAPSHOT_VERSION_CODE: Int = BuildConfig.MAJOR * 1000 + BuildConfig.MINOR

/** The snapshot directory name under a package's root. */
fun snapshotDirName(app: InstalledApp, dateStr: String): String =
    "$dateStr-user_${app.userId}"

/** The metadata file name that sits next to the snapshot directory. */
fun snapshotPropsName(app: InstalledApp, dateStr: String): String =
    "${snapshotDirName(app, dateStr)}.properties"
