package dev.kore.phone

import android.content.Context
import android.os.Build
import android.provider.Settings

object PhoneName {
    private val marketProperties = listOf(
        "ro.product.marketname", "ro.vendor.oplus.market.name", "ro.oppo.market.name", "ro.product.vendor.marketname",
        "ro.config.marketing_name", "ro.product.odm.marketname",
    )

    fun of(context: Context): String = pick(
        deviceName = runCatching { Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME) }.getOrNull(),
        manufacturer = Build.MANUFACTURER,
        marketName = marketProperties.firstNotNullOfOrNull { property(it) },
        model = Build.MODEL,
    )

    fun pick(deviceName: String?, manufacturer: String?, marketName: String?, model: String?): String {
        val name = deviceName?.trim().orEmpty()
        val code = model?.trim().orEmpty()
        if (name.isNotEmpty() && !name.equals(code, ignoreCase = true)) return name
        val market = marketName?.trim().orEmpty()
        if (market.isNotEmpty() && !market.equals(code, ignoreCase = true)) {
            val maker = manufacturer?.trim().orEmpty().replaceFirstChar { it.titlecase() }
            return if (maker.isEmpty() || market.startsWith(maker, ignoreCase = true)) market else "$maker $market"
        }
        return code.ifEmpty { name.ifEmpty { "Android" } }
    }

    private fun property(key: String): String? = runCatching {
        Class.forName("android.os.SystemProperties").getMethod("get", String::class.java).invoke(null, key) as? String
    }.getOrNull()?.trim()?.takeIf { it.isNotEmpty() }
}
