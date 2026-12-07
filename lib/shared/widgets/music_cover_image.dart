import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import '../services/cover_cache_service.dart';

/// 统一的封面图片组件，支持：
/// - HTTP/HTTPS URL（网络图片）
/// - 本地文件路径（如 /data/.../*.jpg）
/// - 无 URL 时通过 CoverCacheService 从 MediaStore 提取（songId + mediaStoreId）
class MusicCoverImage extends StatefulWidget {
  final String? url;
  final String? songId;
  final int? mediaStoreId;
  final double? width;
  final double? height;
  final BoxFit fit;
  final Widget? placeholder;
  final Widget? errorWidget;
  final BorderRadius? borderRadius;
  final int? cacheWidth;
  final int? cacheHeight;
  final FilterQuality filterQuality;

  const MusicCoverImage({
    super.key,
    this.url,
    this.songId,
    this.mediaStoreId,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.placeholder,
    this.errorWidget,
    this.borderRadius,
    this.cacheWidth,
    this.cacheHeight,
    this.filterQuality = FilterQuality.medium,
  });

  /// Apply quality-tier decode/cache limits. Called from App.build().
  static void configureCacheBudget({
    required int maxBytes,
    required int defaultDecodeDimension,
    required int maxDecodeDimension,
  }) {
    _MusicCoverImageState.configureCacheBudget(
      maxBytes: maxBytes,
      defaultDecodeDimension: defaultDecodeDimension,
      maxDecodeDimension: maxDecodeDimension,
    );
  }

  @override
  State<MusicCoverImage> createState() => _MusicCoverImageState();
}

class _MusicCoverImageState extends State<MusicCoverImage> {
  static final LinkedHashMap<String, Uint8List> _cache = LinkedHashMap();
  static final Map<String, List<void Function(Uint8List)>> _pending = {};
  static int _maxCacheBytes = 24 * 1024 * 1024;
  static int _cacheBytes = 0;
  static int _defaultDecodeDimension = 256;
  static int _maxDecodeDimension = 1024;

  static void configureCacheBudget({
    required int maxBytes,
    required int defaultDecodeDimension,
    required int maxDecodeDimension,
  }) {
    _maxCacheBytes = maxBytes;
    _defaultDecodeDimension = defaultDecodeDimension;
    _maxDecodeDimension = maxDecodeDimension;
    while (_cacheBytes > _maxCacheBytes && _cache.isNotEmpty) {
      final oldest = _cache.remove(_cache.keys.first);
      if (oldest != null) _cacheBytes -= oldest.length;
    }
  }

  static final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
    ),
  );

  static final Dio _refererDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      headers: {
        'User-Agent':
            'Mozilla/5.0 (Linux; Android 6.0; Nexus 5 Build/MRA58N) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/139.0.0.0 Mobile Safari/537.36',
      },
    ),
  );

  Uint8List? _bytes;
  bool _loading = true;
  String? _lastKey;
  CancelToken? _activeCancelToken;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(MusicCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.songId != widget.songId ||
        oldWidget.mediaStoreId != widget.mediaStoreId) {
      _load();
    }
  }

  void _load() {
    final url = widget.url;
    // A reused list cell may switch URLs while the previous image is still
    // downloading; cancel that socket instead of letting stale bytes win.
    _activeCancelToken?.cancel('cover request replaced');

    // Case 1: 无 URL — 从 CoverCacheService 获取（MediaStore 提取）
    if (url == null || url.isEmpty) {
      if (widget.songId != null && widget.mediaStoreId != null) {
        _loadFromCoverCache();
      } else {
        setState(() {
          _loading = false;
          _bytes = null;
        });
      }
      return;
    }

    // Case 2: 有 URL — 根据类型加载本地文件或网络图片
    final cacheKey = url;

    if (_lastKey == cacheKey && _bytes != null) {
      setState(() {
        _loading = false;
      });
      return;
    }
    _lastKey = cacheKey;

    // 内存缓存命中
    final cached = _cache.remove(cacheKey);
    if (cached != null) {
      _cache[cacheKey] = cached;
      setState(() {
        _bytes = cached;
        _loading = false;
      });
      return;
    }

    // 正在加载中，加入等待队列
    if (_pending.containsKey(cacheKey)) {
      _pending[cacheKey]!.add((bytes) {
        if (mounted && _lastKey == cacheKey) {
          setState(() {
            _bytes = bytes;
            _loading = false;
          });
        }
      });
      return;
    }

    final cancelToken = CancelToken();
    _activeCancelToken = cancelToken;

    _pending[cacheKey] = [];
    _loading = true;

    // 本地文件路径
    if (_isLocalPath(url)) {
      _readLocalFile(url, cacheKey);
      return;
    }

    // 网络 URL
    _fetchImage(url, cacheKey, cancelToken);
  }

  bool _isLocalPath(String path) {
    return path.startsWith('/') ||
        path.startsWith('\\\\') ||
        path.startsWith('file://');
  }

  Future<void> _readLocalFile(String path, String cacheKey) async {
    try {
      String filePath = path;
      if (filePath.startsWith('file://')) {
        filePath = filePath.substring(7);
      }
      final file = File(filePath);
      if (await file.exists()) {
        final bytes = await file.readAsBytes();
        if (bytes.isNotEmpty) {
          _putCache(cacheKey, bytes);
          if (mounted && _lastKey == cacheKey) {
            setState(() {
              _bytes = bytes;
              _loading = false;
            });
          }
          _notifyPending(cacheKey, bytes);
          return;
        }
      }
    } catch (e) {
      debugPrint('[MusicCoverImage] 本地文件读取失败: $path - $e');
    }
    _onError(cacheKey);
  }

  void _loadFromCoverCache() {
    final songId = widget.songId!;
    final mediaStoreId = widget.mediaStoreId;

    if (_lastKey == songId && _bytes != null) {
      setState(() {
        _loading = false;
      });
      return;
    }
    _lastKey = songId;

    _loading = true;

    // 异步从 CoverCacheService 获取
    _fetchFromCoverCache(songId, mediaStoreId);
  }

  Future<void> _fetchFromCoverCache(
      String songId, int? mediaStoreId) async {
    try {
      final cache = CoverCacheService();
      final bytes = await cache.getArtwork(songId, mediaStoreId: mediaStoreId);

      if (bytes != null && bytes.isNotEmpty) {
        _putCache(songId, bytes);
        if (mounted && _lastKey == songId) {
          setState(() {
            _bytes = bytes;
            _loading = false;
          });
        }
        _notifyPending(songId, bytes);
        return;
      }
    } catch (e) {
      debugPrint('[MusicCoverImage] CoverCache 加载失败: $songId - $e');
    }
    _onError(songId);
  }

  void _putCache(String key, Uint8List bytes) {
    if (bytes.length > _maxCacheBytes) return;
    while (_cacheBytes + bytes.length > _maxCacheBytes && _cache.isNotEmpty) {
      final oldestKey = _cache.keys.first;
      final oldest = _cache.remove(oldestKey);
      if (oldest != null) _cacheBytes -= oldest.length;
    }
    _cache[key] = bytes;
    _cacheBytes += bytes.length;
  }

  void _notifyPending(String key, Uint8List bytes) {
    final callbacks = _pending.remove(key);
    if (callbacks != null) {
      for (final cb in callbacks) {
        cb(bytes);
      }
    }
  }

  Future<void> _fetchImage(
    String imageUrl,
    String cacheKey,
    CancelToken cancelToken,
  ) async {
    // URL 处理：Referer 头、CDN 降级
    var needsReferer = imageUrl.contains('music.126.net');
    if (needsReferer && imageUrl.startsWith('http://')) {
      imageUrl = 'https://${imageUrl.substring(7)}';
    }
    if ((imageUrl.contains('kwcdn.kuwo.cn') ||
            imageUrl.contains('kuwo.cn') ||
            imageUrl.contains('img1.kuwo.cn')) &&
        imageUrl.startsWith('https://')) {
      imageUrl = 'http://${imageUrl.substring(8)}';
    }

    try {
      final dio = needsReferer ? _refererDio : _dio;
      final options = Options(responseType: ResponseType.bytes);
      if (needsReferer) {
        options.headers = {'Referer': 'https://music.163.com'};
      }

      final response = await dio.get<List<int>>(
        imageUrl,
        options: options,
        cancelToken: cancelToken,
      );

      if (response.data == null) {
        _onError(cacheKey);
        return;
      }

      final bytes = Uint8List.fromList(response.data!);

      if (bytes.length < 100) {
        debugPrint(
            '[MusicCoverImage] 响应过小 (${bytes.length} bytes)，可能不是图片: $imageUrl');
        _onError(cacheKey);
        return;
      }

      _putCache(cacheKey, bytes);

      if (mounted && _lastKey == cacheKey) {
        setState(() {
          _bytes = bytes;
          _loading = false;
        });
      }

      _notifyPending(cacheKey, bytes);
    } catch (e) {
      if (cancelToken.isCancelled) return;
      if (!needsReferer) {
        try {
          debugPrint('[MusicCoverImage] 首次加载失败，带 User-Agent 重试: $imageUrl');
          final response = await _refererDio.get<List<int>>(
            imageUrl,
            options: Options(responseType: ResponseType.bytes),
            cancelToken: cancelToken,
          );
          if (response.data != null && response.data!.length >= 100) {
            final bytes = Uint8List.fromList(response.data!);
            _putCache(cacheKey, bytes);
            if (mounted && _lastKey == cacheKey) {
              setState(() {
                _bytes = bytes;
                _loading = false;
              });
            }
            _notifyPending(cacheKey, bytes);
            return;
          }
        } catch (_) {}
      }
      debugPrint('[MusicCoverImage] 加载失败: $imageUrl - $e');
      _onError(cacheKey);
    }
  }

  void _onError(String cacheKey) {
    _pending.remove(cacheKey);
    if (mounted && _lastKey == cacheKey) {
      setState(() {
        _loading = false;
      });
    }
  }

  @override
  void dispose() {
    _activeCancelToken?.cancel('cover widget disposed');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _bytes == null) {
      return widget.errorWidget ?? _buildPlaceholder();
    }

    if (_bytes == null) {
      return widget.errorWidget ?? _buildPlaceholder();
    }

    if (widget.cacheWidth != null && widget.cacheHeight != null) {
      return _wrapImage(_buildImage(widget.cacheWidth!, widget.cacheHeight!));
    }

    // 未显式指定解码尺寸时，按「实际布局尺寸 × 设备像素比」解码。
    // 之前一律落到档位默认值（Android medium = 128px），自适应尺寸的场景
    // （歌单卡片、轮播图等）等于把 ~500px 的显示区域交给 128px 的位图放大，
    // 看起来就是一片模糊。
    return LayoutBuilder(
      builder: (context, constraints) {
        final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
        final width = widget.width ?? constraints.maxWidth;
        final height = widget.height ?? constraints.maxHeight;
        return _wrapImage(
          _buildImage(
            _decodeDimension(width, dpr),
            _decodeDimension(height, dpr),
          ),
        );
      },
    );
  }

  Widget _buildImage(int cacheWidth, int cacheHeight) {
    return Image.memory(
      _bytes!,
      width: widget.width,
      height: widget.height,
      fit: widget.fit,
      gaplessPlayback: true,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      filterQuality: widget.filterQuality,
    );
  }

  Widget _wrapImage(Widget image) {
    if (widget.borderRadius != null) {
      return ClipRRect(borderRadius: widget.borderRadius!, child: image);
    }
    return image;
  }

  static int _decodeDimension(double? dimension, [double dpr = 2.0]) {
    if (dimension == null || !dimension.isFinite || dimension <= 0) {
      return _defaultDecodeDimension;
    }
    final ratio = dpr.isFinite && dpr > 0 ? dpr : 2.0;
    return (dimension * ratio).round().clamp(48, _maxDecodeDimension);
  }

  Widget _buildPlaceholder() {
    if (widget.placeholder != null) return widget.placeholder!;
    final container = Container(
      width: widget.width,
      height: widget.height,
      color: Colors.grey.withValues(alpha: 0.15),
      child: Icon(
        Icons.music_note,
        size: (widget.width ?? 48) * 0.5,
        color: Colors.grey.withValues(alpha: 0.4),
      ),
    );
    if (widget.borderRadius != null) {
      return ClipRRect(borderRadius: widget.borderRadius!, child: container);
    }
    return container;
  }
}
