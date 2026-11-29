package com.example.voice_to_file_app

import android.content.Context
import android.media.AudioManager
import android.media.ToneGenerator
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity: FlutterActivity() {
    private val CHANNEL = "appunti_a_voce/audio"
    private var toneGenerator: ToneGenerator? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

            when (call.method) {
                "startBluetoothSco" -> {
                    try {
                        @Suppress("DEPRECATION")
                        val isBtConnected = audioManager.isBluetoothA2dpOn || audioManager.isBluetoothScoAvailableOffCall

                        if (isBtConnected) {
                            audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                            audioManager.startBluetoothSco()
                            audioManager.isBluetoothScoOn = true
                        } else {
                            audioManager.mode = AudioManager.MODE_NORMAL
                            audioManager.isBluetoothScoOn = false
                        }
                        result.success(isBtConnected)
                    } catch (e: Exception) {
                        result.error("SCO_ERROR", e.message, null)
                    }
                }
                "stopBluetoothSco" -> {
                    try {
                        audioManager.stopBluetoothSco()
                        audioManager.isBluetoothScoOn = false
                        audioManager.mode = AudioManager.MODE_NORMAL
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SCO_ERROR", e.message, null)
                    }
                }
                "playStartTone" -> {
                    try {
                        if (toneGenerator == null) {
                            toneGenerator = ToneGenerator(AudioManager.STREAM_NOTIFICATION, 95)
                        }
                        toneGenerator?.startTone(ToneGenerator.TONE_PROP_BEEP2, 200)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("TONE_ERROR", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onDestroy() {
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            audioManager.stopBluetoothSco()
            audioManager.isBluetoothScoOn = false
            audioManager.mode = AudioManager.MODE_NORMAL
        } catch (_: Exception) {}

        toneGenerator?.release()
        toneGenerator = null
        super.onDestroy()
    }
}
