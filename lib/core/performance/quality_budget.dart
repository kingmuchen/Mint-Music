import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Quality tiers. AMLL word-by-word lyrics are intentionally NOT part of
/// these settings: they stay enabled on every tier and are never degraded.
enum QualityTier { low, medium, high }

class QualitySettings {
  const QualitySettings({
    required this.backgroundStatic,
    required this.blurSigma,
    required this.lyricLineBlur,
    required this.visualizerEnabled,
    required this.visualizerFps,
    required this.spectrumBars,
    required this.imageCacheMaxBytes,
    required this.imageCacheMaxCount,
    required this.coverCacheMaxBytes,
    required this.coverByteCacheMaxBytes,
    required this.artworkSize,
    required this.artworkQuality,
    required this.coverPrefetchLimit,
    required this.defaultDecodeDimension,
    required this.maxDecodeDimension,
  });

  final bool backgroundStatic;
  final double blurSigma;
  final bool lyricLineBlur;
  final bool visualizerEnabled;
  final int visualizerFps;
  final int spectrumBars;

  /// Framework decoded-image cache (PaintingBinding.imageCache).
  final int imageCacheMaxBytes;
  final int imageCacheMaxCount;

  /// MediaStore artwork byte cache (CoverCacheService).
  final int coverCacheMaxBytes;

  /// Network cover byte cache (MusicCoverImage).
  final int coverByteCacheMaxBytes;

  final int artworkSize;
  final int artworkQuality;
  final int coverPrefetchLimit;
  final int defaultDecodeDimension;
  final int maxDecodeDimension;

  static const high = QualitySettings(
    backgroundStatic: false,
    blurSigma: 12,
    lyricLineBlur: true,
    visualizerEnabled: true,
    visualizerFps: 30,
    spectrumBars: 80,
    imageCacheMaxBytes: 48 << 20,
    imageCacheMaxCount: 120,
    coverCacheMaxBytes: 32 << 20,
    coverByteCacheMaxBytes: 24 << 20,
    artworkSize: 512,
    artworkQuality: 90,
    coverPrefetchLimit: 200,
    defaultDecodeDimension: 256,
    maxDecodeDimension: 1024,
  );

  static const medium = QualitySettings(
    backgroundStatic: false,
    blurSigma: 8,
    lyricLineBlur: false,
    visualizerEnabled: true,
    visualizerFps: 20,
    spectrumBars: 48,
    imageCacheMaxBytes: 24 << 20,
    imageCacheMaxCount: 80,
    coverCacheMaxBytes: 16 << 20,
    coverByteCacheMaxBytes: 12 << 20,
    artworkSize: 256,
    artworkQuality: 75,
    coverPrefetchLimit: 80,
    defaultDecodeDimension: 128,
    maxDecodeDimension: 640,
  );

  static const low = QualitySettings(
    backgroundStatic: true,
    blurSigma: 0,
    lyricLineBlur: false,
    visualizerEnabled: false,
    visualizerFps: 15,
    spectrumBars: 24,
    imageCacheMaxBytes: 12 << 20,
    imageCacheMaxCount: 40,
    coverCacheMaxBytes: 8 << 20,
    coverByteCacheMaxBytes: 8 << 20,
    artworkSize: 128,
    artworkQuality: 60,
    coverPrefetchLimit: 30,
    defaultDecodeDimension: 96,
    maxDecodeDimension: 384,
  );
}

final qualityTierProvider = StateProvider<QualityTier>((ref) {
  // Android devices start conservatively; the frame budget monitor can
  // degrade further but never disables the AMLL lyric player.
  if (defaultTargetPlatform == TargetPlatform.android) {
    return QualityTier.medium;
  }
  return QualityTier.high;
});

final qualitySettingsProvider = Provider<QualitySettings>((ref) {
  switch (ref.watch(qualityTierProvider)) {
    case QualityTier.low:
      return QualitySettings.low;
    case QualityTier.medium:
      return QualitySettings.medium;
    case QualityTier.high:
      return QualitySettings.high;
  }
});

/// Watches frame timings and degrades the surrounding visual budget once
/// when the device cannot sustain ~60fps. Only background blur/animation and
/// the visualizer are affected; lyric rendering is never touched.
class FrameBudgetMonitor {
  FrameBudgetMonitor(this._onDegrade);

  final VoidCallback _onDegrade;
  TimingsCallback? _callback;
  int _slowFrames = 0;
  bool _degraded = false;

  static const int _degradeThreshold = 300;
  static const int _frameBudgetMicros = 16667;

  void start() {
    if (_callback != null) return;
    _callback = (List<FrameTiming> timings) {
      for (final timing in timings) {
        final uiMicros = timing.buildDuration.inMicroseconds;
        final rasterMicros = timing.rasterDuration.inMicroseconds;
        if (uiMicros > _frameBudgetMicros ||
            rasterMicros > _frameBudgetMicros) {
          _slowFrames++;
        } else {
          _slowFrames = _slowFrames ~/ 2;
        }
      }
      if (!_degraded && _slowFrames >= _degradeThreshold) {
        _degraded = true;
        _onDegrade();
      }
    };
    SchedulerBinding.instance.addTimingsCallback(_callback!);
  }

  void stop() {
    final callback = _callback;
    if (callback == null) return;
    SchedulerBinding.instance.removeTimingsCallback(callback);
    _callback = null;
  }
}

final frameBudgetMonitorProvider = Provider<FrameBudgetMonitor>((ref) {
  final monitor = FrameBudgetMonitor(() {
    ref.read(qualityTierProvider.notifier).state = QualityTier.low;
  });
  ref.onDispose(monitor.stop);
  return monitor;
});
