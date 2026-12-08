package com.zek.backup.engine.data

import java.io.File

/**
 * A path on the device with just the file operations the engine needs.
 * Deliberately small - [file] stays public so any call site can drop down
 * to plain [java.io.File] when it needs more.
 */
class DeviceFile(val file: File) {

    companion object {
        /** Wraps a path that may be null; null becomes the working directory. */
        fun at(path: String?): DeviceFile = DeviceFile(File(path ?: "."))

        /** A child path of [parent]. */
        fun under(parent: DeviceFile, child: String): DeviceFile =
            DeviceFile(File(parent.file, child))
    }

    val path: String
        get() = file.path

    /** Creates `name` under this directory (parents included) and wraps it. */
    fun newDirectory(name: String): DeviceFile {
        val dir = File(file, name)
        dir.mkdirs()
        return DeviceFile(dir)
    }

    fun readAll(): String =
        if (file.exists()) file.readText() else ""

    /** Writes [text], creating parent directories first. */
    fun writeTo(text: String): Boolean = runCatching {
        file.parentFile?.mkdirs()
        file.writeText(text)
    }.isSuccess
}
