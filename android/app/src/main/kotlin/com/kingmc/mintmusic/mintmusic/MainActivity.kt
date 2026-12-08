package com.kingmc.mintmusic.mintmusic

import android.content.Intent
import android.media.MediaScannerConnection
import android.media.audiofx.AudioEffect
import android.media.audiofx.BassBoost
import android.media.audiofx.DynamicsProcessing
import android.media.audiofx.Equalizer
import android.media.audiofx.Virtualizer
import android.media.audiofx.Visualizer
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import com.ryanheise.audioservice.AudioServiceActivity
import java.io.File

/**
 * 音效链路按立体声建链：音乐播放流是立体声，效果引擎的声道数必须与之一致，
 * 否则 AudioFlinger 会在链路中插入声道数转换。
 */
private const val kEffectChannelCount = 2

private const val AUDIO_EFFECTS_TAG = "MintAudioEffects"

private const val DIRECTORY_CHANNEL = "com.mintmusic/directory"
private const val UPDATE_CHANNEL = "com.mintmusic/update"

class MainActivity : AudioServiceActivity() {
    private val MEDIA_CHANNEL = "com.mintmusic/media"
    private val TAG_WRITER_CHANNEL = "com.mintmusic/tag_writer"
    private val AUDIO_EFFECTS_CHANNEL = "com.mintmusic/audio_effects"
    private val DESKTOP_LYRIC_CHANNEL = "com.mintmusic/desktop_lyric"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MEDIA_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "scanFile" -> {
                        val path = call.arguments as? String ?: ""
                        if (path.isNotEmpty()) {
                            MediaScannerConnection.scanFile(this, arrayOf(path), null, null)
                            result.success(true)
                        } else {
                            result.error("INVALID_ARG", "path is empty", null)
                        }
                    }
                    "openManageStorageSettings" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                            val intent = Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION).apply {
                                data = Uri.parse("package:$packageName")
                            }
                            startActivity(intent)
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DIRECTORY_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "open" -> result.success(
                        openDirectory(call.argument<String>("path") ?: "")
                    )
                    else -> result.notImplemented()
                }
            }

        // 应用内更新：ABI 选择、安装权限检查、FileProvider 拉起系统安装器
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getPrimaryAbi" -> result.success(primaryAbi())
                    "canInstallUnknownApps" -> result.success(
                        Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                            packageManager.canRequestPackageInstalls()
                    )
                    "openInstallPermissionSettings" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            try {
                                val intent = Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:$packageName"),
                                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                startActivity(intent)
                                result.success(true)
                            } catch (_: Exception) {
                                result.success(false)
                            }
                        } else {
                            result.success(false)
                        }
                    }
                    "installApk" -> result.success(
                        installApk(call.argument<String>("path").orEmpty())
                    )
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TAG_WRITER_CHANNEL)
            .setMethodCallHandler(TagWriterHandler(this))

        val audioEffectsHandler = AudioEffectsHandler()
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_EFFECTS_CHANNEL)
            .setMethodCallHandler(audioEffectsHandler)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, "$AUDIO_EFFECTS_CHANNEL/visualizer")
            .setStreamHandler(audioEffectsHandler)

        // 桌面歌词(系统级悬浮窗)
        val desktopLyricChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DESKTOP_LYRIC_CHANNEL)
        val desktopLyricHandler = DesktopLyricOverlayHandler(this)
        desktopLyricHandler.attachChannel(desktopLyricChannel)
        desktopLyricChannel.setMethodCallHandler(desktopLyricHandler)
    }

    @Suppress("DEPRECATION")
    private fun primaryAbi(): String {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            Build.SUPPORTED_ABIS.firstOrNull().orEmpty()
        } else {
            Build.CPU_ABI
        }
    }

    private fun isPathInside(root: String?, target: File): Boolean {
        if (root.isNullOrEmpty()) return false
        val canonicalRoot = File(root).canonicalPath
        val canonicalTarget = target.canonicalPath
        return canonicalTarget == canonicalRoot ||
            canonicalTarget.startsWith(canonicalRoot + File.separator)
    }

    /** 用应用私有目录中的 APK 拉起系统安装器，拒绝应用私有目录之外的路径。 */
    private fun installApk(path: String): Boolean {
        if (path.isEmpty()) return false
        return try {
            val apk = File(path).canonicalFile
            val roots = listOf(
                cacheDir.path,
                filesDir.path,
                getExternalFilesDir(null)?.path,
            )
            if (roots.none { isPathInside(it, apk) }) return false
            if (!apk.exists() || !apk.name.endsWith(".apk", ignoreCase = true)) return false

            val uri = FileProvider.getUriForFile(this, "${packageName}.fileprovider", apk)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    /**
     * 在系统文件管理器中打开目录。
     *
     * 优先用系统 DocumentsProvider（externalstorage）的 document URI —— 这是
     * DocumentsUI / 各家文件管理器能准确跳转到该子目录的 URI。之前用本应用
     * FileProvider 的 content URI 时，部分文件管理器只认到 provider 根部，
     * 表现为「点开目录却跳到根目录」。
     */
    private fun openDirectory(path: String): Boolean {
        if (path.isEmpty()) return false
        return try {
            val documentUri = if (path.startsWith("content://") || path.startsWith("file://")) {
                Uri.parse(path)
            } else {
                buildExternalStorageDocumentUri(File(path))
                    ?: FileProvider.getUriForFile(
                        this,
                        "${packageName}.fileprovider",
                        File(path),
                    )
            }

            // 1) 优先直接跳进文件管理器。部分厂商机型的文件管理器不响应
            //    ACTION_VIEW 目录 URI，此时会走到下面的目录选择器兜底。
            val types = listOf(
                DocumentsContract.Document.MIME_TYPE_DIR,
                "resource/folder",
                "*/*",
            )
            for (type in types) {
                val intent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(documentUri, type)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                try {
                    startActivity(intent)
                    return true
                } catch (_: Exception) {
                    // 该 MIME 没有匹配的活动，继续尝试下一个。
                }
            }

            // 2) 兜底：用与「添加插件」选目录相同的系统 ACTION_OPEN_DOCUMENT_TREE，
            //    并通过 EXTRA_INITIAL_URI 定位到目录框中的那一级目录。
            val initialUri = if (path.startsWith("content://")) {
                Uri.parse(path)
            } else {
                buildTreeDocumentUri(documentUri)
            }
            val pickerIntent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                if (initialUri != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    putExtra(DocumentsContract.EXTRA_INITIAL_URI, initialUri)
                }
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
            }
            try {
                startActivity(pickerIntent)
                return true
            } catch (_: Exception) {
                false
            }
        } catch (_: Exception) {
            false
        }
    }

    /** document URI -> 同目录的 tree URI，供 EXTRA_INITIAL_URI 使用。 */
    private fun buildTreeDocumentUri(documentUri: Uri): Uri? {
        return try {
            val authority = documentUri.authority ?: return null
            val documentId = DocumentsContract.getDocumentId(documentUri)
            DocumentsContract.buildTreeDocumentUri(authority, documentId)
        } catch (_: Exception) {
            null
        }
    }

    /** 把内部/SD 卡存储路径转成 externalstorage provider 的 document URI。 */
    private fun buildExternalStorageDocumentUri(file: File): Uri? {
        return try {
            val canonical = file.canonicalPath
            val authority = "com.android.externalstorage.documents"

            fun build(root: String, idPrefix: String): Uri? = when {
                canonical == root ->
                    DocumentsContract.buildDocumentUri(authority, "$idPrefix:")
                canonical.startsWith("$root${File.separator}") ->
                    DocumentsContract.buildDocumentUri(
                        authority,
                        "$idPrefix:${canonical.substring(root.length + 1)}",
                    )
                else -> null
            }

            build(Environment.getExternalStorageDirectory().canonicalPath, "primary")
                ?.let { return it }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val storageManager = getSystemService(StorageManager::class.java)
                for (volume in storageManager.storageVolumes) {
                    val root = volume.directory?.canonicalPath ?: continue
                    build(root, volume.uuid ?: "primary")?.let { return it }
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    private inner class AudioEffectsHandler : MethodChannel.MethodCallHandler,
        EventChannel.StreamHandler {
        private var sessionId: Int? = null
        private var visualizerEnabled = false
        private var visualizer: Visualizer? = null
        private var eventSink: EventChannel.EventSink? = null
        private var equalizer: Equalizer? = null
        private var bassBoost: BassBoost? = null
        private var virtualizer: Virtualizer? = null
        private var balance: DynamicsProcessing? = null

        // A DynamicsProcessing engine with every built-in stage (PreEQ, MBC,
        // PostEQ, limiter) disabled from the start. Constructing with `null`
        // enables the default engine: a 6-band MBC (-60dB threshold) plus a
        // -3dB peak limiter which squash/amplify the whole signal into harsh
        // clipping ("麦很炸"). setAllChannelsTo() afterwards cannot tear down
        // stages the engine architecture already enabled at construction time,
        // so the transparent config must be passed in the constructor. Balance
        // only adjusts per-channel input gain (millibels, dB * 100).
        //
        // 声道数必须与播放流一致（音乐是立体声）。之前写死为 1 会让
        // DynamicsProcessing 引擎按单声道建链，AudioFlinger 需要在链路里做
        // 单声道 <-> 立体声转换；部分机型（小米 15 Pro）的转换实现会引入
        // 底噪/电流声，且声道数只有 1 时右声道增益永远写不进去（向右平衡无效）。
        private val transparentDpConfig: DynamicsProcessing.Config by lazy {
            DynamicsProcessing.Config.Builder(
                DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                kEffectChannelCount,
                false, 0, // pre-EQ off
                false, 0, // MBC off
                false, 0, // post-EQ off
                false,    // limiter off
            ).build()
        }

        override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
            when (call.method) {
                "apply" -> {
                    try {
                        val previousSessionId = sessionId
                        sessionId = (call.argument<Number>("sessionId"))?.toInt()
                        if (previousSessionId != sessionId) releaseEffects()
                        applyEffects(call)
                        result.success(true)
                    } catch (error: Throwable) {
                        // AudioEffect support varies by vendor and by output route.
                        // A failed effect must never make playback fail.
                        releaseEffects()
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }

        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
            eventSink = events
            if (visualizerEnabled) startVisualizerIfNeeded()
        }

        override fun onCancel(arguments: Any?) {
            eventSink = null
            release(visualizer)
            visualizer = null
        }

        private fun applyEffects(call: MethodCall) {
            val id = sessionId ?: run {
                releaseEffects()
                return
            }
            val master = call.argument<Boolean>("masterEnabled") == true
            visualizerEnabled = call.argument<Boolean>("visualizerEnabled") == true

            if (visualizerEnabled) startVisualizerIfNeeded() else {
                release(visualizer)
                visualizer = null
            }

            // Effects are created lazily once per audio session and afterwards
            // stay attached AND enabled for the whole session. Turning an effect
            // on/off only changes its parameters, never `enabled`: toggling
            // `enabled` on a live session makes the audio HAL bypass/insert the
            // effect and reconfigure the whole effect chain, which produces a
            // loud transient burst ("关闭瞬间声音突然增大"), worse when several
            // effects are attached. Neutral parameters (flat EQ, 0 bass, 0
            // surround, 0dB balance) are transparent, so "off" needs no bypass.
            // This mirrors the reference players (CeruMusic / Mio-Music), which
            // build their audio graph once and only change node parameter
            // values.
            applyEqualizer(call, id, master)
            applyBassBoost(call, id, master)
            applySurround(call, id, master)
            applyBalance(call, id, master)
        }

        private fun applyEqualizer(call: MethodCall, id: Int, master: Boolean) {
            val enabled = master && call.argument<Boolean>("equalizerEnabled") == true
            try {
                val eq = equalizer ?: if (enabled) {
                    Equalizer(0, id).also { equalizer = it }
                } else return
                val range = eq.bandLevelRange
                val bands = call.argument<List<*>>("equalizerBands").orEmpty()
                for (index in 0 until minOf(eq.numberOfBands.toInt(), bands.size)) {
                    // "Off" is a flat EQ (0dB every band) on the same instance.
                    val gainDb = if (enabled) (bands[index] as? Number)?.toDouble() ?: 0.0 else 0.0
                    val level = (gainDb * 100.0).toInt().coerceIn(range[0].toInt(), range[1].toInt())
                    eq.setBandLevel(index.toShort(), level.toShort())
                }
                eq.enabled = true
            } catch (_: Throwable) {
                release(equalizer)
                equalizer = null
            }
        }

        private fun applyBassBoost(call: MethodCall, id: Int, master: Boolean) {
            val enabled = master && call.argument<Boolean>("bassBoostEnabled") == true
            try {
                val bass = bassBoost ?: if (enabled) {
                    BassBoost(0, id).also { bassBoost = it }
                } else return
                if (bass.strengthSupported) {
                    // "Off" is strength 0 (no boost) on the same instance.
                    val strength = if (enabled) {
                        val gain = (call.argument<Number>("bassBoostGain")?.toDouble() ?: 0.0)
                            .coerceIn(0.0, 12.0)
                        (gain / 12.0 * 1000.0).toInt()
                    } else 0
                    bass.setStrength(strength.toShort())
                }
                bass.enabled = true
            } catch (_: Throwable) {
                release(bassBoost)
                bassBoost = null
            }
        }

        // 音效开关的原则（与 Mio-Music / CeruMusic 一致）：
        //   实例在一个 audio session 内只创建一次并常驻，开关只改参数。
        // 在正在播放的链路上新建或释放一个效果，会让 audio HAL 重新配置整条
        // 效果链，表现为"一瞬间声音突然增大"的爆音。所以：
        //   - 关闭 = 强度/增益归零，实例保留；
        //   - 只有 session 变化或发生异常时才 release（见 releaseEffects）。
        private fun applySurround(call: MethodCall, id: Int, master: Boolean) {
            val enabled = master && call.argument<Boolean>("surroundEnabled") == true

            // The reference players mix a reverb wet signal on top of the dry one
            // and never raise the overall level; very high Virtualizer strengths
            // are known to push loudness/clipping on many devices, so the
            // strengths are capped lower.
            val strength = when (call.argument<String>("surroundMode")) {
                "large" -> 700
                "medium" -> 500
                else -> 300
            }
            try {
                // "Off" is strength 0 on the same instance, never a bypass.
                val surround = virtualizer ?: if (enabled) {
                    Virtualizer(0, id).also { virtualizer = it }
                } else return
                if (surround.strengthSupported) {
                    surround.setStrength((if (enabled) strength else 0).toShort())
                }
                surround.enabled = true
                android.util.Log.d(
                    AUDIO_EFFECTS_TAG,
                    "virtualizer applied enabled=$enabled strength=${if (enabled) strength else 0}",
                )
            } catch (_: Throwable) {
                release(virtualizer)
                virtualizer = null
            }
        }

        private fun applyBalance(call: MethodCall, id: Int, master: Boolean) {
            val value = (call.argument<Number>("balance")?.toDouble() ?: 0.0)
                .coerceIn(-1.0, 1.0)
            val enabled = android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P &&
                master && call.argument<Boolean>("balanceEnabled") == true

            try {
                // 同样只在首次开启时建链；关闭或居中都只把增益写回 0dB。
                val dp = balance ?: if (enabled && value != 0.0) {
                    DynamicsProcessing(0, id, transparentDpConfig).also { balance = it }
                } else return
                // Same semantics as the reference player: only the opposite
                // channel is attenuated (never boosted). "Off" is 0dB on both
                // channels of the same instance. The gain unit is millibels,
                // so decibels must be multiplied by 100.
                val leftDb = if (enabled && value > 0) -24.0 * value else 0.0
                val rightDb = if (enabled && value < 0) 24.0 * value else 0.0
                val channels = dp.getChannelCount()
                if (channels > 0) {
                    dp.setInputGainbyChannel(0, (leftDb * 100.0).toFloat())
                }
                if (channels > 1) {
                    dp.setInputGainbyChannel(1, (rightDb * 100.0).toFloat())
                }
                dp.enabled = true
                android.util.Log.d(
                    AUDIO_EFFECTS_TAG,
                    "dynamicsProcessing applied channels=$channels " +
                        "leftDb=$leftDb rightDb=$rightDb",
                )
            } catch (_: Throwable) {
                release(balance)
                balance = null
            }
        }

        // Effects are only released when the audio session changes or an error
        // occurs, never on a setting toggle (toggles are parameter-only).
        // Disabling an effect before releasing it is still required: a
        // release() on an enabled effect can leave the instance attached to the
        // audio session.
        private fun release(effect: AudioEffect?) {
            if (effect == null) return
            try { effect.enabled = false } catch (_: Throwable) { }
            try { effect.release() } catch (_: Throwable) { }
        }

        private fun release(effect: Visualizer?) {
            if (effect == null) return
            try { effect.enabled = false } catch (_: Throwable) { }
            try { effect.release() } catch (_: Throwable) { }
        }

        private fun releaseEffects() {
            release(visualizer)
            release(equalizer)
            release(bassBoost)
            release(virtualizer)
            release(balance)
            equalizer = null
            bassBoost = null
            virtualizer = null
            balance = null
            visualizer = null
        }

        private fun startVisualizerIfNeeded() {
            val id = sessionId ?: return
            if (eventSink == null || visualizer != null) return
            try {
                val captureSize = Visualizer.getCaptureSizeRange()[1].coerceAtMost(512)
                val v = Visualizer(id)
                v.captureSize = captureSize
                v.scalingMode = Visualizer.SCALING_MODE_NORMALIZED
                v.setDataCaptureListener(object : Visualizer.OnDataCaptureListener {
                    override fun onWaveFormDataCapture(
                        visualizer: Visualizer?, waveform: ByteArray?, samplingRate: Int
                    ) = Unit

                    override fun onFftDataCapture(
                        visualizer: Visualizer?, fft: ByteArray?, samplingRate: Int
                    ) {
                        val sink = eventSink ?: return
                        val data = fft ?: return
                        val bars = ArrayList<Double>(32)
                        val binCount = minOf(32, data.size / 2)
                        for (index in 0 until binCount) {
                            val real = data[index * 2].toInt()
                            val imaginary = data[index * 2 + 1].toInt()
                            val magnitude = kotlin.math.sqrt(
                                (real * real + imaginary * imaginary).toDouble()
                            ) / 181.0
                            bars.add(magnitude.coerceIn(0.0, 1.0))
                        }
                        runOnUiThread { sink.success(bars) }
                    }
                }, Visualizer.getMaxCaptureRate() / 3, false, true)
                v.enabled = true
                visualizer = v
            } catch (_: Throwable) {
                release(visualizer)
                visualizer = null
            }
        }
    }
}
