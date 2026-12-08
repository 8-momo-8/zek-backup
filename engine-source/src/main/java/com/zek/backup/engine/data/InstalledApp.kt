package com.zek.backup.engine.data

/**
 * The facts zek collected about one installed app with `package-info`:
 * identity, versions, install paths and the granted permissions. These feed
 * snapshot metadata; nothing here queries PackageManager itself.
 */
class InstalledApp(
    val packageName: String,
    val label: String,
    val appVersion: String?,
    val appVersionCode: Int,
    val userId: Int,
    val installPath: String?,
    val splitPaths: Array<String>,
    val systemApp: Boolean,
    val permissions: List<String>,
)
