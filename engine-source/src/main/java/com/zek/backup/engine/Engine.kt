package com.zek.backup.engine

import android.content.Context
import com.charleskorn.kaml.Yaml
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

/**
 * Process-wide engine state and the snapshot metadata format.
 *
 * The format is fixed on purpose: pretty JSON on write, unknown keys ignored
 * on read, and a YAML attempt as a fallback for metadata documents this
 * engine did not write.
 */
object Engine {

    @OptIn(ExperimentalSerializationApi::class)
    val json: Json = Json {
        ignoreUnknownKeys = true
        prettyPrint = true
    }

    @OptIn(ExperimentalSerializationApi::class)
    val yaml: Yaml = Yaml()

    var installContextOverride: Context? = null

    inline fun <reified T> encode(value: T): String = json.encodeToString(value)

    inline fun <reified T> decode(text: String): T =
        try {
            json.decodeFromString(text)
        } catch (_: Throwable) {
            yaml.decodeFromString(text)
        }
}
