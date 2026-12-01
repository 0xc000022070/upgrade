package dev.luisnquin.upgrade

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

const val RECORD_AUDIO_REQUEST = 3903

class Dictation(
    private val activity: Activity,
    private val channel: MethodChannel,
) {
    private var asking: MethodChannel.Result? = null
    private val handler = Handler(Looper.getMainLooper())
    private val recorder = Recorder(channel)

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "record" -> record(result)
            "finish" -> {
                val recorded = recorder.finish()
                // Posted, so the answer lands behind the audio the reader had already queued.
                handler.post { result.success(recorded) }
            }
            "discard" -> { recorder.finish(); result.success(null) }
            else -> result.notImplemented()
        }
    }

    private fun record(result: MethodChannel.Result) {
        if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            if (asking != null) {
                result.success("denied")
                return
            }
            asking = result
            activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), RECORD_AUDIO_REQUEST)
            return
        }
        result.success(if (recorder.start()) "listening" else "unavailable")
    }

    fun onPermission(granted: Boolean) {
        val result = asking ?: return
        asking = null
        result.success(if (granted) "granted" else "denied")
    }

    fun pause() = recorder.cut()

    fun destroy() {
        recorder.finish()
        handler.removeCallbacksAndMessages(null)
    }
}
