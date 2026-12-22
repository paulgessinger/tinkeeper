package com.paulgessinger.tinkeeper.design

import android.text.format.DateFormat
import java.text.Normalizer
import java.text.NumberFormat
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.temporal.TemporalAccessor
import java.util.Locale

/** The app only speaks English, but writes dates and numbers as usual in the user's region. */
val appLocale: Locale
    get() = Locale.Builder().setLanguage("en").setRegion(Locale.getDefault().country).build()

/** Which parts of a date to show. Their order depends on the region. */
enum class DateStyle(val skeleton: String) {
    /** "Thu 24 Dec" */
    WEEKDAY("EEEdMMM"),
    WEEKDAY_YEAR("EEEdMMMy"),

    /** "24 Dec 2026" */
    DAY("dMMMy"),

    /** To be read aloud. */
    WEEKDAY_LONG("EEEEdMMMM"),
    DAY_LONG("dMMMMy"),
}

fun LocalDate.text(style: DateStyle): String = format(style.skeleton)

fun Instant.day(zone: ZoneId = ZoneId.systemDefault()): LocalDate = atZone(zone).toLocalDate()

fun Instant.time(is24Hour: Boolean): String =
    atZone(ZoneId.systemDefault()).format(if (is24Hour) "Hm" else "hma")

private fun TemporalAccessor.format(skeleton: String): String =
    DateTimeFormatter.ofPattern(DateFormat.getBestDateTimePattern(appLocale, skeleton), appLocale).format(this)

fun Double.text(maxDecimals: Int, isGrouped: Boolean = true): String =
    NumberFormat.getNumberInstance(appLocale).run {
        maximumFractionDigits = maxDecimals
        isGroupingUsed = isGrouped
        format(this@text)
    }

/** A weight or volume being typed, with a comma or a point. */
object AmountText {
    fun parse(text: String): Double? = text.trim().replace(',', '.').toDoubleOrNull()?.takeIf { it.isFinite() }

    fun format(amount: Double): String = amount.text(maxDecimals = 3, isGrouped = false)
}

private val marks = Regex("\\p{Mn}+")

/** For searching: "crème" is found by "Creme". */
fun String.containsLoosely(other: String): Boolean = simplified().contains(other.simplified())

private fun String.simplified(): String = Normalizer.normalize(this, Normalizer.Form.NFD).replace(marks, "").lowercase()
