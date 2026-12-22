package com.paulgessinger.tinkeeper.settings

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import java.net.Inet6Address
import java.net.InetAddress
import java.net.UnknownHostException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl

/** From Android 17 on, the user has to allow connections to the home network. Without that they time out. */
object LocalNetwork {
    // Only a name, which older versions are never asked about.
    @SuppressLint("InlinedApi")
    const val PERMISSION = Manifest.permission.ACCESS_LOCAL_NETWORK

    suspend fun hasToAsk(context: Context, server: HttpUrl): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.CINNAMON_BUN) return false
        if (context.checkSelfPermission(PERMISSION) == PackageManager.PERMISSION_GRANTED) return false
        return withContext(Dispatchers.IO) {
            try {
                InetAddress.getAllByName(server.host).any(::isLocal)
            } catch (_: UnknownHostException) {
                // Finding these names is not allowed either.
                server.host.endsWith(".local")
            }
        }
    }

    /** Tailscale's own addresses are not local, because VPNs are exempt. */
    fun isLocal(address: InetAddress): Boolean {
        if (address.isSiteLocalAddress || address.isLinkLocalAddress) return true
        if (address !is Inet6Address) return false
        val bytes = address.address.map { it.toInt() and 0xff }
        val isPrivate = bytes[0] and 0xfe == 0xfc
        return isPrivate && bytes.take(6) != tailscale
    }

    /** fd7a:115c:a1e0::/48 */
    private val tailscale = listOf(0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0)
}
