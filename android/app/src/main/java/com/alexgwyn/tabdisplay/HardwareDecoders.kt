package com.alexgwyn.tabdisplay

import android.media.MediaCodecInfo
import android.media.MediaCodecInfo.CodecCapabilities
import android.media.MediaCodecList

/** Use the same hardware inventory for HELLO and every subsequent stream configuration. */
internal object HardwareDecoders {
    private val codecs by lazy {
        MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter {
            !it.isEncoder && it.isHardwareAccelerated
        }
    }

    private fun forType(mime: String) = codecs.filter { info ->
        info.supportedTypes.any { it.equals(mime, ignoreCase = true) }
    }.distinctBy { it.canonicalName }

    private val hevc by lazy { forType("video/hevc") }
    private val avc by lazy { forType("video/avc") }

    val mask: Int get() = (if (hevc.isEmpty()) 0 else CodecMask.HEVC) or
        (if (avc.isEmpty()) 0 else CodecMask.H264)

    val lowLatencyHevc: Boolean get() = hevc.any {
        runCatching {
            it.getCapabilitiesForType("video/hevc").isFeatureSupported(CodecCapabilities.FEATURE_LowLatency)
        }.getOrDefault(false)
    }

    private data class Candidate(val name: String, val priority: Int, val report: String)

    private fun probe(info: MediaCodecInfo, mime: String, w: Int, h: Int, fps: Int): Candidate {
        val video = try {
            info.getCapabilitiesForType(mime).videoCapabilities
        } catch (_: RuntimeException) {
            null
        } ?: return Candidate(info.name, 2, "capabilities unavailable")

        fun supported(rate: Int) = runCatching { video.areSizeAndRateSupported(w, h, rate.toDouble()) }.getOrNull()
        val size = runCatching { video.isSizeSupported(w, h) }.getOrNull()
        val rate = supported(fps)
        val priority = when {
            rate == true -> 0
            size == true -> 1
            size == null -> 2
            else -> 3
        }
        if (!BuildConfig.DEBUG) return Candidate(info.name, priority, "")
        val rates = listOf(fps, 60, 30).distinct().joinToString(" ") {
            val answer = if (it == fps) rate else supported(it)
            "${it}fps=${answer ?: "unknown"}"
        }
        return Candidate(info.name, priority, "size=${size ?: "unknown"} $rates")
    }

    // Preserve platform order among ties. Keep unadvertised modes last since vendor
    // capability tables can be conservative. Only a successful start selects a decoder.
    fun candidates(isHevc: Boolean, w: Int, h: Int, fps: Int): Array<String> {
        val mime = if (isHevc) "video/hevc" else "video/avc"
        return (if (isHevc) hevc else avc)
            .map { probe(it, mime, w, h, fps) }
            .sortedBy { it.priority }
            .flatMap { listOf(it.name, it.report) }
            .toTypedArray()
    }
}
