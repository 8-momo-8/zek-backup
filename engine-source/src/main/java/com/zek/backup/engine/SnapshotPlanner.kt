package com.zek.backup.engine

import com.zek.backup.engine.data.DeviceFile
import com.zek.backup.engine.data.InstalledApp
import java.time.LocalDateTime

/**
 * Chooses where a snapshot will live: a directory named
 * `<timestamp>-user_<profileId>` under the package's root, and a properties
 * file of the same name next to it holding the metadata. The directory is
 * created here on purpose - the CLI writes its archives into it immediately
 * afterwards.
 */
class SnapshotPlanner(
    app: InstalledApp,
    root: DeviceFile,
) {

    val snapshotDir: DeviceFile

    val propsFile: DeviceFile

    init {
        val stamp = SNAPSHOT_DATE_FORMATTER.format(LocalDateTime.now())
        snapshotDir = root.newDirectory(snapshotDirName(app, stamp))
        propsFile = DeviceFile.under(root, snapshotPropsName(app, stamp))
    }
}
