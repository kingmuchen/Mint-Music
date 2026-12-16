abstract class AppRoutes {
  AppRoutes._();

  static const String home = '/';
  static const String discover = '/discover';
  static const String library = '/library';
  static const String local = '/local';
  static const String download = '/download';
  static const String settings = '/settings';
  static const String search = '/search';
  static const String playlistDetail = '/playlist/:id';
  static const String localPlaylistDetail = '/library/playlist/:id';
  static const String artistDetail = '/artist/:id';

  /// 用歌手名构造详情页路径（名称做 URL 编码，避免特殊字符破坏路由匹配）。
  static String artistDetailPath(String name) =>
      '/artist/${Uri.encodeComponent(name)}';

  static const String recentlyPlayed = '/recently-played';
  static const String recognize = '/recognize';
  static const String tagEditor = '/tag-editor';
  static const String pluginManagement = '/plugin-management';
  static const String fullPlayer = '/player/full';
  static const String lyric = '/player/lyric';
}
