package com.example.voice_to_file_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val CHANNEL = "appunti_a_voce/audio"

    private var toneGenerator: ToneGenerator? = null
    private var lastToneStreamType: Int = -1

    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingScoReceiver: BroadcastReceiver? = null
    private var pendingTimeoutRunnable: Runnable? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager

            when (call.method) {
                "getBluetoothStatus" -> {
                    val info = getConnectedBluetoothInfo(audioManager)
                    result.success(
                        mapOf(
                            "connected" to info.first,
                            "deviceName" to (info.second ?: "")
                        )
                    )
                }

                "startBluetoothSco" -> {
                    val useBluetooth = call.argument<Boolean>("useBluetooth") ?: true
                    startAudioRouting(audioManager, useBluetooth, result)
                }

                "stopBluetoothSco" -> {
                    stopAudioRouting(audioManager)
                    result.success(true)
                }

                "playStartTone" -> {
                    val bluetoothActive = call.argument<Boolean>("bluetoothActive") ?: false
                    playStartTone(bluetoothActive, result)
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun getConnectedBluetoothInfo(audioManager: AudioManager): Pair<Boolean, String?> {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val commDevices = audioManager.availableCommunicationDevices
                val btComm = commDevices.firstOrNull {
                    it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                } ?: commDevices.firstOrNull {
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                }
                if (btComm != null) {
                    return Pair(true, btComm.productName?.toString())
                }
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val inputs = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
                val btInput = inputs.firstOrNull {
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                        (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                            it.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
                }
                if (btInput != null) {
                    return Pair(true, btInput.productName?.toString())
                }

                val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                val btOutput = outputs.firstOrNull {
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                        it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
                        (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                            it.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
                }
                if (btOutput != null) {
                    return Pair(true, btOutput.productName?.toString())
                }
            }

            @Suppress("DEPRECATION")
            if (audioManager.isBluetoothA2dpOn || audioManager.isBluetoothScoOn) {
                return Pair(true, "Bluetooth")
            }
        } catch (_: Exception) {}

        return Pair(false, null)
    }

    private fun clearPendingCallbacks() {
        pendingTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingTimeoutRunnable = null
        pendingScoReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: Exception) {}
        }
        pendingScoReceiver = null
    }

    private fun startAudioRouting(
        audioManager: AudioManager,
        useBluetooth: Boolean,
        result: MethodChannel.Result
    ) {
        clearPendingCallbacks()

        // Mantiene lo schermo attivo durante la registrazione vocale per evitare sospensioni di Android
        try {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } catch (_: Exception) {}

        val btInfo = getConnectedBluetoothInfo(audioManager)
        if (!useBluetooth || !btInfo.first) {
            resetAudioRoute(audioManager)
            result.success(
                mapOf(
                    "active" to false,
                    "connected" to btInfo.first,
                    "deviceName" to (btInfo.second ?: ""),
                    "mode" to "phone"
                )
            )
            return
        }

        val deviceName = btInfo.second ?: "Bluetooth"

        // 1. Android 12+ (API 31+): routing ufficiale con setCommunicationDevice (SCO e LE Audio)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                audioManager.mode = AudioManager.MODE_IN_COMMUNICATION

                val commDevices = audioManager.availableCommunicationDevices
                val btDevice = commDevices.firstOrNull {
                    it.type == AudioDeviceInfo.TYPE_BLE_HEADSET
                } ?: commDevices.firstOrNull {
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                }

                if (btDevice != null) {
                    val routed = audioManager.setCommunicationDevice(btDevice)
                    if (routed) {
                        var completed = false
                        val startMs = System.currentTimeMillis()
                        val pollRunnable = object : Runnable {
                            override fun run() {
                                if (completed) return
                                val current = audioManager.communicationDevice
                                val elapsed = System.currentTimeMillis() - startMs
                                val isReady = current != null &&
                                    (current.id == btDevice.id ||
                                        current.type == AudioDeviceInfo.TYPE_BLE_HEADSET ||
                                        current.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO)

                                if (isReady || elapsed >= 1400L) {
                                    completed = true
                                    if (!isReady) {
                                        resetAudioRoute(audioManager)
                                    }
                                    // Attesa hardware per aprire completamente lo stream microfono BT
                                    mainHandler.postDelayed({
                                        result.success(
                                            mapOf(
                                                "active" to isReady,
                                                "connected" to true,
                                                "deviceName" to (btDevice.productName?.toString() ?: deviceName),
                                                "mode" to if (isReady) "bluetooth" else "phone"
                                            )
                                        )
                                    }, if (isReady) 450L else 100L)
                                } else {
                                    mainHandler.postDelayed(this, 60L)
                                }
                            }
                        }
                        pendingTimeoutRunnable = pollRunnable
                        mainHandler.postDelayed(pollRunnable, 80L)
                        return
                    }
                }
            } catch (_: Exception) {}
        }

        // 2. Android <= 11 (o fallback SCO): attendi conferma reale SCO_AUDIO_STATE_CONNECTED
        try {
            audioManager.mode = AudioManager.MODE_IN_COMMUNICATION

            @Suppress("DEPRECATION")
            if (audioManager.isBluetoothScoOn) {
                mainHandler.postDelayed({
                    result.success(
                        mapOf(
                            "active" to true,
                            "connected" to true,
                            "deviceName" to deviceName,
                            "mode" to "bluetooth"
                        )
                    )
                }, 350L)
                return
            }

            var finished = false
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    val state = intent?.getIntExtra(AudioManager.EXTRA_SCO_AUDIO_STATE, -1) ?: -1
                    if (!finished && state == AudioManager.SCO_AUDIO_STATE_CONNECTED) {
                        finished = true
                        clearPendingCallbacks()
                        @Suppress("DEPRECATION")
                        audioManager.isBluetoothScoOn = true
                        mainHandler.postDelayed({
                            result.success(
                                mapOf(
                                    "active" to true,
                                    "connected" to true,
                                    "deviceName" to deviceName,
                                    "mode" to "bluetooth"
                                )
                            )
                        }, 450L)
                    } else if (!finished && state == AudioManager.SCO_AUDIO_STATE_ERROR) {
                        finished = true
                        clearPendingCallbacks()
                        resetAudioRoute(audioManager)
                        result.success(
                            mapOf(
                                "active" to false,
                                "connected" to true,
                                "deviceName" to deviceName,
                                "mode" to "phone"
                            )
                        )
                    }
                }
            }

            pendingScoReceiver = receiver
            registerReceiver(receiver, IntentFilter(AudioManager.ACTION_SCO_AUDIO_STATE_UPDATED))

            val timeoutRunnable = Runnable {
                if (!finished) {
                    finished = true
                    clearPendingCallbacks()
                    @Suppress("DEPRECATION")
                    val active = audioManager.isBluetoothScoOn
                    if (!active) {
                        resetAudioRoute(audioManager)
                    }
                    result.success(
                        mapOf(
                            "active" to active,
                            "connected" to true,
                            "deviceName" to deviceName,
                            "mode" to if (active) "bluetooth" else "phone"
                        )
                    )
                }
            }
            pendingTimeoutRunnable = timeoutRunnable
            mainHandler.postDelayed(timeoutRunnable, 1800L)

            @Suppress("DEPRECATION")
            audioManager.startBluetoothSco()
            @Suppress("DEPRECATION")
            audioManager.isBluetoothScoOn = true
        } catch (_: Exception) {
            clearPendingCallbacks()
            resetAudioRoute(audioManager)
            result.success(
                mapOf(
                    "active" to false,
                    "connected" to false,
                    "deviceName" to "",
                    "mode" to "phone"
                )
            )
        }
    }

    private fun resetAudioRoute(audioManager: AudioManager) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                audioManager.clearCommunicationDevice()
            } else {
                @Suppress("DEPRECATION")
                audioManager.stopBluetoothSco()
                @Suppress("DEPRECATION")
                audioManager.isBluetoothScoOn = false
            }
        } catch (_: Exception) {}
        try {
            audioManager.mode = AudioManager.MODE_NORMAL
        } catch (_: Exception) {}
    }

    private fun stopAudioRouting(audioManager: AudioManager) {
        clearPendingCallbacks()
        try {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } catch (_: Exception) {}
        resetAudioRoute(audioManager)
    }

    private fun playStartTone(bluetoothActive: Boolean, result: MethodChannel.Result) {
        try {
            // Quando il canale vocale Bluetooth e' attivo, usiamo STREAM_VOICE_CALL per inviare il beep
            // direttamente negli auricolari senza forzare uno switch verso A2DP.
            val streamType = if (bluetoothActive) {
                AudioManager.STREAM_VOICE_CALL
            } else {
                AudioManager.STREAM_NOTIFICATION
            }

            if (toneGenerator == null || lastToneStreamType != streamType) {
                toneGenerator?.release()
                toneGenerator = ToneGenerator(streamType, 92)
                lastToneStreamType = streamType
            }

            toneGenerator?.startTone(ToneGenerator.TONE_PROP_BEEP2, 200)
            result.success(true)
        } catch (e: Exception) {
            result.error("TONE_ERROR", e.message, null)
        }
    }

    override fun onDestroy() {
        try {
            val audioManager = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            stopAudioRouting(audioManager)
        } catch (_: Exception) {}

        toneGenerator?.release()
        toneGenerator = null
        super.onDestroy()
    }
}
