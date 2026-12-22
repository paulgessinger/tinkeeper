package com.paulgessinger.tinkeeper.api

import java.time.Instant
import java.time.LocalDate
import java.time.OffsetDateTime
import java.util.UUID
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNamingStrategy

/** The server's JSON. Nothing is left out when sending, because it wants some fields even if they are empty. */
@OptIn(ExperimentalSerializationApi::class)
val TinkeeperJson = Json {
    namingStrategy = JsonNamingStrategy.SnakeCase
    encodeDefaults = true
    // A newer server may send more.
    ignoreUnknownKeys = true
}

/** For types whose `toString` is what the server expects. */
abstract class TextSerializer<T : Any>(name: String, private val parse: (String) -> T) : KSerializer<T> {
    override val descriptor = PrimitiveSerialDescriptor("tinkeeper.$name", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: T) = encoder.encodeString(value.toString())

    override fun deserialize(decoder: Decoder): T {
        val text = decoder.decodeString()
        return try {
            parse(text)
        } catch (error: RuntimeException) {
            throw SerializationException("Not valid as ${descriptor.serialName}: $text", error)
        }
    }
}

object UuidSerializer : TextSerializer<UUID>("id", UUID::fromString)

object DaySerializer : TextSerializer<LocalDate>("day", LocalDate::parse)

object MomentSerializer : TextSerializer<Instant>("moment", { OffsetDateTime.parse(it).toInstant() })

object PackageShapeSerializer : KSerializer<PackageShape> {
    override val descriptor = PrimitiveSerialDescriptor("tinkeeper.shape", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: PackageShape) = encoder.encodeString(value.key)

    /** A newer server may know more shapes. */
    override fun deserialize(decoder: Decoder): PackageShape {
        val key = decoder.decodeString()
        return PackageShape.entries.find { it.key == key } ?: PackageShape.OTHER
    }
}
