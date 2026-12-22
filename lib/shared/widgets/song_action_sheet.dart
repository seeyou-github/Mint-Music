import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/platform/file_manager_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_font_manager.dart';
import '../../core/theme/theme_provider.dart';
import '../utils/tag_editor_location.dart';
import '../../core/l10n/l10n.dart';
import '../../features/discover/application/search_providers.dart';
import '../../features/library/application/playlist_providers.dart';
import '../../features/library/domain/models/playlist.dart';
import '../../features/library/domain/models/recently_played.dart';
import '../../features/local/application/local_providers.dart';
import '../../features/blacklist/application/blacklist_providers.dart';
import '../../features/player/application/desktop_lyric_sync.dart';
import '../../features/player/application/playback_context.dart';
import '../../features/player/application/playback_controller.dart';
import '../../features/player/domain/models/song.dart';
import '../../features/player/presentation/playback_source_navigation.dart';
import '../../features/player/presentation/widgets/lyric_search_sheet.dart';
import '../../features/radio/application/radio_session.dart';
import '../../features/download/application/download_providers.dart';
import '../../features/settings/application/font_providers.dart';
import '../../features/settings/application/settings_providers.dart';
import '../../features/settings/data/settings_service.dart';
import '../../features/plugin/application/plugin_providers.dart';
import '../../features/plugin/domain/plugin_types.dart';
import '../../features/plugin/domain/source_id_mapping.dart';
import 'playlist_manager.dart';
import 'sleep_timer_picker.dart';

const _sheetAnimationStyle = AnimationStyle(
  duration: Duration(milliseconds: 220),
  reverseDuration: Duration(milliseconds: 180),
);

String _estimateSize(String qualityId, int durationSec) {
  if (durationSec <= 0) return '';
  final kbps = <String, int>{
    '128k': 128,
    '192k': 192,
    '320k': 320,
    'flac': 1000,
    'flac24bit': 2000,
    'hires': 3000,
    'atmos': 500,
    'master': 3000,
  };
  final bitrate = kbps[qualityId] ?? 320;
  final sizeBytes = bitrate * 1000 ~/ 8 * durationSec;
  if (sizeBytes < 1024 * 1024)
    return '${(sizeBytes / 1024).toStringAsFixed(1)}KB';
  return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(2)}MB';
}

/// 弹层最大高度占屏高的比例：横屏时可用高度很小，限制后内容可滚动，
/// 既不会出现黄黑斜条，也不会让弹层顶满全屏。
const double _sheetMaxHeightRatio = 0.85;

/// 通用可滚动底部弹层容器：拖拽条与标题固定在顶部，内容区超出时滚动。
///
/// 修复横屏/小屏下的 "BOTTOM OVERFLOWED BY xxx PIXELS"：
/// Flutter 在 `isScrollControlled == false` 时会把弹层高度限制为
/// 9/16 屏高（见 SDK 中 `_defaultScrollControlDisabledMaxHeightRatio`），
/// 而这些弹层用的是 `Column(mainAxisSize: min)` + 固定子项，
/// 高度一变就会溢出成黄黑斜条。
class _ScrollableSheet extends ConsumerWidget {
  final String? title;

  /// 标题下方的内容，超出时自动滚动。
  final List<Widget> children;

  const _ScrollableSheet({required this.children, this.title});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 这类二级弹层也要跟随主题：原来写死深色底 + 白字，浅色主题下成异类。
    final colors = ref.watch(themeColorsProvider);
    return Container(
      decoration: BoxDecoration(
        color: colors.dialogSurface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
      ),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * _sheetMaxHeightRatio,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 8),
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: colors.divider,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              if (title != null) ...[
                const SizedBox(height: 16),
                Text(
                  title!,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: colors.textPrimary,
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [...children, const SizedBox(height: 16)],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class SongActionSheet extends ConsumerStatefulWidget {
  final Song song;
  final List<Song>? playlistSongs;
  final bool showDownload;
  final bool showEditTag;
  final bool showDelete;
  final VoidCallback? onDelete;

  /// 是否显示「移除」（用于从当前歌单 / 收藏集合中移除歌曲）。
  final bool showRemove;
  final VoidCallback? onRemove;
  final bool compactMode;

  /// 调用方传入的来源快照（最近播放记录里保存的来源 + 音乐平台）。
  ///
  /// 有值时「更多」弹框会在歌手下方显示「来源：歌单《xxx》」等信息并支持
  /// 点击跳回对应页面；播放页的 compactMode 不传，改用当前播放上下文。
  final PlaybackOrigin? origin;

  /// 播放页更多菜单里，本地歌曲「编辑标签」的入口。
  ///
  /// 与 [showEditTag] 的区别：那个是列表页用的，内部自己 push 标签编辑页；
  /// 这里交给调用方（播放页），因为弹层关闭后由页面 context 跳转更稳。
  final VoidCallback? onEditTag;

  /// 播放页更多菜单里「将当前背景添加到渐变背景」的入口。
  ///
  /// 只有播放页会传；弹层关掉后由页面自己做取色 / 持久化。
  final VoidCallback? onUseAsBackground;

  /// 首个主操作是否用「下一首播放」取代「播放」。
  ///
  /// - `false`（默认）：显示「播放」，行为由 [playlistSongs] 决定
  ///   （传入列表 = 整张列表依次播放，否则仅播放当前这一首）。
  /// - `true`：显示「下一首播放」，把当前歌曲插到播放队列中「正在播放的那首」
  ///   之后，**不会**替换播放队列（队列为空时才会直接开始播放它）。
  ///
  /// 语义对齐 MusicFree 的 `TrackPlayer.addNext`。
  final bool showPlayNextInsteadOfPlay;

  const SongActionSheet({
    super.key,
    required this.song,
    this.playlistSongs,
    this.showDownload = true,
    this.showEditTag = false,
    this.showDelete = false,
    this.onDelete,
    this.showRemove = false,
    this.onRemove,
    this.compactMode = false,
    this.showPlayNextInsteadOfPlay = false,
    this.onEditTag,
    this.onUseAsBackground,
    this.origin,
  });

  static Future<void> show(
    BuildContext context, {
    required Song song,
    List<Song>? playlistSongs,
    bool showDownload = true,
    bool showEditTag = false,
    bool showDelete = false,
    VoidCallback? onDelete,
    bool showRemove = false,
    VoidCallback? onRemove,
    bool showPlayNextInsteadOfPlay = false,
    VoidCallback? onEditTag,
    PlaybackOrigin? origin,
  }) {
    return showModalBottomSheet(
      context: context,
      // 用根导航器弹出，避免被 AppShell 中悬浮的迷你播放器遮挡
      useRootNavigator: true,
      sheetAnimationStyle: _sheetAnimationStyle,
      backgroundColor: Colors.transparent,
      builder: (context) => SongActionSheet(
        song: song,
        playlistSongs: playlistSongs,
        showDownload: showDownload,
        showEditTag: showEditTag,
        showDelete: showDelete,
        onDelete: onDelete,
        showRemove: showRemove,
        onRemove: onRemove,
        showPlayNextInsteadOfPlay: showPlayNextInsteadOfPlay,
        onEditTag: onEditTag,
        origin: origin,
      ),
    );
  }

  /// Shows a compact player menu with only 4 options:
  /// 添加到歌单, 下载, 分享, 倍速
  static Future<void> showPlayerMenu(
    BuildContext context, {
    required Song song,
    VoidCallback? onEditTag,
    VoidCallback? onUseAsBackground,
  }) {
    return showModalBottomSheet(
      context: context,
      // 用根导航器弹出，避免被迷你播放器遮挡
      useRootNavigator: true,
      sheetAnimationStyle: _sheetAnimationStyle,
      backgroundColor: Colors.transparent,
      builder: (context) => SongActionSheet(
        song: song,
        showDownload: true,
        compactMode: true,
        onEditTag: onEditTag,
        onUseAsBackground: onUseAsBackground,
      ),
    );
  }

  /// 弹出播放速度选择（播放页的「倍速」按钮也复用这里）。
  static Future<void> showSpeedPicker(BuildContext context, WidgetRef ref) {
    return _SongActionSheetState.showSpeedPicker(context, ref);
  }

  /// 选择下载音质。
  ///
  /// 播放页顶部的下载按钮直接调用这个（不经过 ActionSheet）。
  static void showDownloadQualityPicker(BuildContext context, Song song) {
    // DI.FM 电台歌曲是预解析好的签名直链：没有音质档位可选，也不该让用户
    // 误以为能选 320K，直接按当前播放地址下载。
    if (song.source == 'difm') {
      startDirectDownload(context, song);
      return;
    }
    final container = ProviderScope.containerOf(context);
    final manager = container.read(musicSourceManagerProvider);
    // 弹层底色 / 文字跟随主题：原来写死深色块 + 白字，浅色主题下和整体不一致。
    final themeColors = container.read(themeColorsProvider);
    // 数据源歌曲的 source 是数据源插件（不提供播放），下载音质要看真正
    // 出面解析地址的那个播放源。
    final sourceId =
        manager.effectivePlaybackSourceForSong(song) ?? song.source ?? 'wy';
    // 下载音质与播放音质是两套声明：插件可能「能播 320k、只能下 128k」。
    final qualities = manager.getDownloadQualitiesForSourceId(sourceId);
    final gated = manager.getLoginGatedQualities(
      sourceId,
      usage: QualityUsage.download,
    );

    showModalBottomSheet(
      useRootNavigator: true,
      context: context,
      sheetAnimationStyle: _sheetAnimationStyle,
      backgroundColor: themeColors.dialogSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).padding.bottom),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.9,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(height: 12),
                  Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: themeColors.textPrimary.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    ctx.tr('选择下载音质'),
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: themeColors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ...qualities.map(
                    (q) => _buildQualityItem(
                      ctx,
                      q,
                      song,
                      gated: gated.contains(q),
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 一个下载音质选项。
  ///
  /// [gated] 为 true 表示该档位需要登录才能用：照常列出但置灰（让用户知道
  /// 有这个音质、只是缺登录），点击给出「去哪里填凭据」的提示，而不是静默
  /// 降级到低音质。
  static Widget _buildQualityItem(
    BuildContext ctx,
    String q,
    Song song, {
    bool gated = false,
  }) {
    // 文字色跟随「外观设置 → 字体颜色」：原来写死白字，浅色主题下弹层是浅底，
    // 白字几乎看不见。
    final colors = ProviderScope.containerOf(
      ctx,
      listen: false,
    ).read(themeColorsProvider);
    return InkWell(
      onTap: () {
        if (gated) {
          ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
            SnackBar(
              content: Text(
                ctx.tr(
                  '「${getQualityDisplayName(q)}」需要先在插件管理 → 该插件 → 凭据 里填写登录信息',
                ),
              ),
              duration: const Duration(seconds: 3),
            ),
          );
          return;
        }
        // startDownload 内部会关闭这个弹层，这里不要再 pop 一次。
        startDownload(ctx, song, q);
      },
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    getQualityDisplayName(q),
                    style: TextStyle(
                      color: gated
                          ? colors.textPrimary.withValues(alpha: 0.35)
                          : colors.textPrimary,
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    gated
                        ? ctx.tr('需登录')
                        : '${ctx.tr(kQualityDescription[q] ?? '')}  ${_estimateSize(q, song.duration)}',
                    style: TextStyle(
                      color: gated
                          ? Colors.orange.withValues(alpha: 0.9)
                          : colors.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              gated ? Icons.lock_outline : Icons.download_outlined,
              color: colors.textSecondary,
              size: 20,
            ),
          ],
        ),
      ),
    );
  }

  /// 开始下载（静态版，供播放页的下载按钮复用）。
  static Future<void> startDownload(
    BuildContext context,
    Song song,
    String quality,
  ) async {
    // 先拿到 messenger / container：下面会关闭当前弹层，context 随即失效。
    final messenger = ScaffoldMessenger.of(context);
    final container = ProviderScope.containerOf(context);
    Navigator.pop(context);
    // 关掉弹层后原 context 已不可用，后面的提示文案、重新选择都用 messenger 的
    // context（它挂在 App 根部，任何时刻都有效）。
    final uiContext = messenger.context;
    try {
      final repo = container.read(downloadRepositoryProvider);
      await repo.addTask(song: song, quality: quality);
      // onTaskStarted 回调会显示 "开始下载 xxx" 通知
    } catch (e) {
      final err = e.toString();
      if (err.contains('UNSUPPORTED_QUALITY')) {
        final q = err.split(':').last;
        _showTransientSnack(
          messenger,
          SnackBar(
            content: Text(
              uiContext.tr('「${getQualityDisplayName(q)}」不受当前音源支持，请选择其他音质'),
            ),
            backgroundColor: Colors.orange,
            action: SnackBarAction(
              label: uiContext.tr('重新选择'),
              textColor: Colors.white,
              onPressed: () =>
                  SongActionSheet.showDownloadQualityPicker(uiContext, song),
            ),
          ),
        );
        return;
      }
      _showTransientSnack(
        messenger,
        SnackBar(
          content: Text(uiContext.tr('下载失败: $e')),
          backgroundColor: Colors.red,
        ),
        duration: const Duration(seconds: 3),
      );
    }
  }

  /// 按当前播放地址直接下载（DI.FM 等预解析直链音源）。
  ///
  /// 这类音源的地址就是签名直链，音质由电台决定，所以跳过音质选择弹层。
  /// 调用方负责先关闭自己所在的弹层（这里的 context 需要仍然有效）。
  static Future<void> startDirectDownload(
    BuildContext context,
    Song song,
  ) async {
    final url = song.sourceUrl?.trim() ?? '';
    final messenger = ScaffoldMessenger.of(context);
    if (url.isEmpty) {
      _showTransientSnack(
        messenger,
        SnackBar(
          content: Text(messenger.context.tr('当前没有可下载的播放地址')),
          backgroundColor: Colors.orange,
        ),
        duration: const Duration(seconds: 3),
      );
      return;
    }
    final container = ProviderScope.containerOf(context);
    final uiContext = messenger.context;
    try {
      final repo = container.read(downloadRepositoryProvider);
      await repo.addTask(song: song, url: url);
    } catch (e) {
      // 「已下载完成 / 正在下载」是正常提示，不用套「下载失败」。
      final raw = e.toString().replaceFirst('Exception: ', '');
      final known = raw.contains('歌曲已下载完成') || raw.contains('歌曲正在下载中');
      if (!uiContext.mounted) return;
      _showTransientSnack(
        messenger,
        SnackBar(
          content: Text(known ? uiContext.tr(raw) : uiContext.tr('下载失败: $e')),
          backgroundColor: known ? Colors.orange : Colors.red,
        ),
        duration: const Duration(seconds: 3),
      );
    }
  }

  /// 显示一条**一定会自动消失**的提示。
  ///
  /// 不能只依赖 `SnackBar.duration`：Flutter 只在「入场动画播完后的某次 build
  /// 且当前路由正好是前台」时才启动自动关闭计时器（scaffold.dart 里
  /// `ScaffoldMessengerState.build`）。在关闭底部弹层的同一帧弹出提示时计时器
  /// 可能永远不启动（实测「不受当前音源支持」那条会一直挂在底部不消失）。
  /// 这里自己兜底关一次。
  static void _showTransientSnack(
    ScaffoldMessengerState messenger,
    SnackBar bar, {
    Duration? duration,
  }) {
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(bar);
    final wait = (duration ?? bar.duration) + const Duration(milliseconds: 300);
    Future<void>.delayed(wait, () {
      if (!messenger.mounted) return;
      messenger.hideCurrentSnackBar(reason: SnackBarClosedReason.timeout);
    });
  }

  @override
  ConsumerState<SongActionSheet> createState() => _SongActionSheetState();
}

class _SongActionSheetState extends ConsumerState<SongActionSheet> {
  /// 当前主题色：弹层内的文字 / 分割线统一用它，避免写死深色主题的值。
  ThemeColors get _colors => ref.read(themeColorsProvider);

  bool _isFavorited = false;

  @override
  void initState() {
    super.initState();
    _checkFavorited();
  }

  void _checkFavorited() {
    final playlistsAsync = ref.read(playlistsProvider);
    setState(() {
      _isFavorited = playlistsAsync.when(
        data: (playlists) {
          final favorites = playlists
              .where((p) => p.id == '__favorites__')
              .firstOrNull;
          if (favorites == null) return false;
          return favorites.songs.any((s) => s.id == widget.song.id);
        },
        loading: () => false,
        error: (_, __) => false,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final themeColors = ref.watch(themeColorsProvider);
    final playlistsAsync = ref.watch(playlistsProvider);
    final blacklist = ref.watch(blacklistProvider);
    final bottomPadding = MediaQuery.of(context).padding.bottom;

    // 两种模式都用主题色：原来「播放页的更多菜单」（compactMode）写死深色底 +
    // 白字，浅色主题下变成一块黑框，和歌曲列表里的更多弹框完全两个样子。
    final colors = themeColors;

    return Container(
      decoration: BoxDecoration(
        color: _colors.dialogSurface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.only(bottom: bottomPadding + 16),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: AppSpacing.md),
                Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: _colors.divider,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                // 顶部固定四行：歌曲 / 歌手 / 专辑（+ 播放页的「来源」）。
                _buildMetaRows(colors, includeSource: widget.compactMode),
                const SizedBox(height: AppSpacing.sm),
                Divider(
                  height: 1,
                  color: widget.compactMode ? _colors.divider : _colors.divider,
                ),
                // --- Compact mode (player menu: 4 options matching play queue style) ---
                if (widget.compactMode) ...[
                  _buildActionItem(
                    colors: colors,
                    icon: Icons.add_to_photos,
                    label: context.tr('添加到歌单'),
                    onTap: () => _showAddToPlaylist(colors, playlistsAsync),
                    skipPop: true,
                  ),
                  if (widget.onUseAsBackground != null)
                    _buildActionItem(
                      colors: colors,
                      icon: Icons.gradient,
                      label: context.tr('将当前背景添加到渐变背景'),
                      onTap: widget.onUseAsBackground!,
                    ),
                  // 「下载」「桌面歌词」留在播放页图标按钮上；倍速 / 定时关闭
                  // 在播放页被评论按钮占用后挪到这里。
                  //
                  // 本地歌曲例外：播放页的评论按钮位置已经换成常用开关
                  // （Android → 桌面歌词，桌面端 → 定时关闭），这里不再重复列。
                  if (Platform.isAndroid) ...[
                    if (!widget.song.isLocal) _buildDesktopLyricItem(colors),
                    _buildSpeedItem(colors),
                  ] else ...[
                    if (!widget.song.isLocal) const SleepTimerMenuTile(),
                    _buildSpeedItem(colors),
                  ],
                  // 本地歌曲：先「编辑标签」，其下再提供「搜索歌词」（搜到
                  // 的歌词可直接写进歌曲文件）；在线歌曲保持原有入口。
                  if (widget.song.isLocal) ..._buildLocalSongItems(colors),
                  _buildSearchLyricItem(colors),
                  _buildLyricSettingsItem(colors),
                  ..._buildBlacklistItems(colors, blacklist),
                ],
                // --- Full mode (song context menu) ---
                if (!widget.compactMode) ...[
                  if (widget.showPlayNextInsteadOfPlay)
                    _buildActionItem(
                      colors: colors,
                      icon: Icons.playlist_play,
                      label: context.tr('下一首播放'),
                      onTap: _playNext,
                    ),
                  _buildActionItem(
                    colors: colors,
                    icon: Icons.playlist_add,
                    label: context.tr('加入播放列表'),
                    onTap: _appendToQueue,
                  ),
                  if (widget.showDownload)
                    _buildActionItem(
                      colors: colors,
                      icon: Icons.download_outlined,
                      label: context.tr('下载'),
                      onTap: _download,
                      skipPop: true,
                    ),
                  _buildActionItem(
                    colors: colors,
                    icon: Icons.add_to_photos,
                    label: context.tr('添加到歌单'),
                    onTap: () => _showAddToPlaylist(colors, playlistsAsync),
                    skipPop: true,
                  ),
                  _buildFavoriteItem(colors),
                  ..._buildBlacklistItems(colors, blacklist),
                  if (widget.showRemove && widget.onRemove != null)
                    _buildActionItem(
                      colors: colors,
                      icon: Icons.remove_circle_outline,
                      label: context.tr('移除'),
                      onTap: widget.onRemove!,
                      iconColor: _colors.error,
                      labelColor: _colors.error,
                    ),
                  if (widget.showDelete && widget.onDelete != null)
                    _buildActionItem(
                      colors: colors,
                      icon: Icons.delete_outline,
                      label: context.tr('删除'),
                      onTap: widget.onDelete!,
                      iconColor: _colors.error,
                      labelColor: _colors.error,
                    ),
                  if (widget.showEditTag)
                    _buildActionItem(
                      colors: colors,
                      icon: Icons.edit,
                      label: context.tr('编辑标签'),
                      onTap: () =>
                          context.push(tagEditorLocationFor(widget.song)),
                    ),
                  // 本地歌曲：紧跟在「编辑标签」下方提供「搜索歌词」（搜到的
                  // 歌词可直接写进歌曲文件）。在线歌曲的歌词入口在播放详情页。
                  if (widget.song.isLocal) _buildSearchLyricItem(colors),
                  // Windows：用系统文件管理器打开歌曲所在的目录
                  if (Platform.isWindows &&
                      (widget.song.filePath ?? '').isNotEmpty)
                    _buildActionItem(
                      colors: colors,
                      icon: Icons.folder_open_outlined,
                      label: context.tr('打开歌曲所在文件夹'),
                      onTap: () async {
                        // 注意：这个菜单项（_buildActionItem）在调用 onTap 之前
                        // 已经自己 Navigator.pop 过一次弹层了，这里**不能再 pop**：
                        // 再 pop 一次会把下面的页面路由（本地页）也弹掉，表现为
                        // 「右侧界面所有控件看不见」。
                        // 先把 messenger 和文案取出来：后面是异步的，等 Explorer
                        // 打开后再用 context 会失效。
                        final messenger = ScaffoldMessenger.of(context);
                        final errorText = context.tr('无法打开所在文件夹');
                        final path = widget.song.filePath ?? '';
                        // 打开这首歌实际所在的目录并选中文件，而不是固定打开
                        // 下载目录：本地扫描目录里的歌曲并不在下载目录下。
                        final opened =
                            await FileManagerService.revealFileOrOpenFolder(
                              path,
                            );
                        if (opened) return;
                        messenger.showSnackBar(
                          SnackBar(content: Text(errorText)),
                        );
                      },
                    ),
                ],
                const SizedBox(height: AppSpacing.lg),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 歌曲 / 歌手 / 来源 / 专辑，全部可点击。
  ///
  /// 歌曲名、歌手名直接搜索；专辑能拿到 id 时打开专辑详情，否则按专辑名到
  /// 「专辑」分类里搜索，专辑名缺失时不显示专辑行；来源（最近播放记录里的
  /// 来源，或播放页菜单的当前播放上下文）紧跟在歌手下方，可打开对应的歌单 /
  /// 榜单 / 专辑 / 作者 / 搜索页。
  Widget _buildMetaRows(ThemeColors colors, {bool includeSource = false}) {
    final song = widget.song;
    final album = _albumName;
    final sourceRow = _buildSourceRow(colors, allowLive: includeSource);
    final filePath = song.filePath;
    // 本地歌曲补一行「格式，大小(MB)，时长：hh:mm:ss，比特率:k」，放在专辑下方。
    final localInfo = song.isLocal && filePath != null && filePath.isNotEmpty
        ? ref.watch(localTrackInfoProvider(filePath)).valueOrNull?.description
        : null;
    return Column(
      children: [
        _buildMetaRow(
          colors,
          label: context.tr('歌曲'),
          value: song.title,
          // 歌名必须完整显示：宽度不够时自动换行，不限行数、不省略。
          wrap: true,
          // 复制纯歌名；搜索带「- 歌手」后缀（见 [_songSearchKeyword]）。
          onTap: () {
            _copyMetaValue(song.title);
            _searchFor(_songSearchKeyword(song));
          },
        ),
        if (song.artist.trim().isNotEmpty)
          _buildMetaRow(
            colors,
            label: context.tr('歌手'),
            value: song.artist,
            // 歌手名同样完整显示，宽度不够就换行。
            wrap: true,
            onTap: () {
              _copyMetaValue(song.artist);
              unawaited(_openArtist());
            },
          ),
        ?sourceRow,
        if (album != null)
          _buildMetaRow(
            colors,
            label: context.tr('专辑'),
            value: '《$album》',
            onTap: () {
              // 复制纯专辑名（界面上显示的《》书名号不带进剪贴板）。
              _copyMetaValue(album);
              _openAlbum();
            },
          ),
        if (localInfo != null)
          _buildMetaRow(colors, label: context.tr('信息'), value: localInfo),
      ],
    );
  }

  Widget _buildMetaRow(
    ThemeColors colors, {
    required String label,
    required String value,
    VoidCallback? onTap,
    bool showChevron = false,
    Color? valueColor,
    bool wrap = false,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          crossAxisAlignment: wrap
              ? CrossAxisAlignment.start
              : CrossAxisAlignment.center,
          children: [
            Icon(
              Icons.format_list_bulleted,
              size: 20,
              color: _colors.textSecondary,
            ),
            const SizedBox(width: AppSpacing.md),
            Text(
              '$label：',
              style: TextStyle(fontSize: 15, color: _colors.textSecondary),
            ),
            Expanded(
              child: wrap
                  ? Text(
                      value,
                      softWrap: true,
                      style: TextStyle(
                        fontSize: 15,
                        color: valueColor ?? _colors.textPrimary,
                      ),
                    )
                  : Text(
                      value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        color: valueColor ?? _colors.textPrimary,
                      ),
                    ),
            ),
            if (showChevron)
              Icon(Icons.chevron_right, size: 18, color: _colors.textHint),
          ],
        ),
      ),
    );
  }

  /// 可展示、可搜索的专辑名：空值与本地歌曲的「未知专辑」占位都算拿不到。
  String? get _albumName {
    final album = widget.song.album.trim();
    if (album.isEmpty || album == '未知专辑') return null;
    return album;
  }

  /// 「来源」行：显示当前播放来源（或最近播放记录里保存的来源），
  /// 歌单（含我的收藏）/ 榜单 / 专辑 / 作者 / 搜索可点击打开来源页。
  Widget? _buildSourceRow(ThemeColors colors, {required bool allowLive}) {
    final origin = _resolveOrigin(allowLive: allowLive);
    if (origin == null || origin.isEmpty) return null;
    final clickable = _canOpenOrigin(origin);
    return _buildMetaRow(
      colors,
      label: context.tr('来源'),
      value: _originLabel(origin),
      onTap: clickable ? _openSource : null,
      showChevron: clickable,
      valueColor: clickable ? _colors.primary : _colors.textHint,
    );
  }

  /// 解析当前要展示的来源快照。
  ///
  /// 优先用调用方传入的持久化来源（最近播放记录），其次在播放页菜单
  /// （[allowLive]）里用当前播放上下文；电台按歌曲对应的歌单展示。
  PlaybackOrigin? _resolveOrigin({
    required bool allowLive,
    bool watchRadio = true,
  }) {
    final stored = widget.origin;
    if (stored != null && !stored.isEmpty) return stored;
    if (!allowLive) return null;
    final ctx = PlaybackContext.instance;
    if (ctx.type == PlaybackSourceType.unknown) return null;

    // 记录播放时的音乐平台与插件音源，供打开详情页时使用。
    final songSource =
        (widget.song.metadataSourceId ?? widget.song.source ?? '').trim();
    final platform = songSource.isEmpty
        ? null
        : SourceIdMapping.baseIdOf(songSource);

    if (ctx.type == PlaybackSourceType.radio) {
      final session = watchRadio
          ? ref.watch(radioSessionProvider)
          : ref.read(radioSessionProvider);
      final playlist = session?.songPlaylists[widget.song.id];
      if (playlist != null) {
        return PlaybackOrigin(
          type: PlaybackSourceType.playlist,
          id: playlist.id,
          name: playlist.title,
          platform: platform,
          source: songSource.isEmpty ? null : songSource,
        );
      }
    }
    return PlaybackOrigin(
      type: ctx.type,
      id: ctx.id,
      name: ctx.name,
      platform: platform,
      source: songSource.isEmpty ? null : songSource,
      sourceMeta: ctx.sourceMeta,
    );
  }

  String _originLabel(PlaybackOrigin origin) {
    final name = (origin.name ?? '').trim();
    String wrap(String label) {
      if (name.isEmpty) return context.tr(label);
      return context.tr('$label《$name》');
    }

    return switch (origin.type) {
      PlaybackSourceType.search => wrap('搜索'),
      PlaybackSourceType.playlist =>
        origin.id == '__favorites__' && name.isEmpty
            ? context.tr('我的收藏')
            : wrap('歌单'),
      PlaybackSourceType.rank => wrap('榜单'),
      PlaybackSourceType.album => wrap('专辑'),
      PlaybackSourceType.artist => wrap('作者'),
      PlaybackSourceType.local => context.tr('本地'),
      PlaybackSourceType.radio => wrap('电台'),
      PlaybackSourceType.unknown => '',
    };
  }

  bool _canOpenOrigin(PlaybackOrigin origin) {
    switch (origin.type) {
      case PlaybackSourceType.playlist:
      case PlaybackSourceType.rank:
      case PlaybackSourceType.album:
      case PlaybackSourceType.artist:
        return (origin.id ?? '').trim().isNotEmpty;
      case PlaybackSourceType.search:
        return (origin.name ?? origin.id ?? '').trim().isNotEmpty;
      case PlaybackSourceType.local:
      case PlaybackSourceType.radio:
      case PlaybackSourceType.unknown:
        return false;
    }
  }

  /// 关闭菜单后打开来源页：先关掉播放详情页，再跳转到对应页面。
  ///
  /// 使用记录下来的音乐平台 / 插件音源打开；原插件已卸载或更换时，
  /// 由 [openPlaybackSource] / 搜索页回退到同平台的其它可用插件。
  void _openSource() {
    final context = this.context;
    final container = ProviderScope.containerOf(context, listen: false);
    // 跳转过程中菜单 / 播放页都会被关闭，先把来源快照下来。
    final origin = _resolveOrigin(
      allowLive: widget.compactMode,
      watchRadio: false,
    );
    if (origin == null || origin.isEmpty || !_canOpenOrigin(origin)) return;

    final recordedSource = (origin.source ?? '').trim();
    final recordedPlatform = (origin.platform ?? '').trim();
    final songSource =
        (widget.song.metadataSourceId ?? widget.song.source ?? '').trim();
    final targetSource = recordedSource.isNotEmpty
        ? recordedSource
        : recordedPlatform.isNotEmpty
        ? recordedPlatform
        : songSource;

    if (origin.type == PlaybackSourceType.search) {
      final query = (origin.name ?? origin.id ?? '').trim();
      if (query.isEmpty) return;
      Navigator.pop(context);
      unawaited(
        openSearchForQuery(
          container,
          query,
          source: targetSource.isEmpty ? null : targetSource,
        ),
      );
      return;
    }

    final id = (origin.id ?? '').trim();
    if (id.isEmpty || !canOpenPlaybackSource(origin.type)) return;
    Navigator.pop(context);
    unawaited(
      openPlaybackSource(
        container,
        type: origin.type,
        id: id,
        name: origin.name,
        sourceMeta: origin.sourceMeta,
        song: widget.song,
        platform: targetSource.isEmpty ? null : targetSource,
      ),
    );
  }

  /// 点歌手：直接打开歌手个人页（作者详情）。
  ///
  /// 歌曲里没有作者 id，先按歌手名到歌曲的元数据音源里搜出作者条目；
  /// 多歌手时先让用户选择；本地歌曲或搜不到时，打开搜索页的「作者」分类。
  Future<void> _openArtist() async {
    final names = splitArtistNames(widget.song.artist);
    if (names.isEmpty) return;
    final context = this.context;
    final container = ProviderScope.containerOf(context, listen: false);
    final local = widget.song.isLocal;
    final source = widget.song.metadataSourceId;

    var name = names.first;
    if (names.length > 1) {
      final picked = await _showArtistPicker(context, names);
      if (picked == null || !context.mounted) return;
      name = picked;
    }
    Navigator.pop(context);
    if (!local) {
      final artist = await resolveArtistByName(
        container,
        name: name,
        source: source ?? '',
      );
      if (artist != null) {
        await openArtistDetail(container, artist: artist);
        return;
      }
    }
    await openSearchForQuery(
      container,
      name,
      tab: SearchTab.artists,
      source: local ? null : source,
    );
  }

  /// 多歌手时让用户选择要进入哪位歌手；取消返回 null（保留歌曲菜单）。
  Future<String?> _showArtistPicker(BuildContext context, List<String> names) {
    final colors = _colors;
    return showDialog<String>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: colors.dialogSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360, maxHeight: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, AppSpacing.xs),
                child: Text(
                  ctx.tr('选择歌手'),
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: colors.textPrimary,
                  ),
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
                  children: [
                    for (final name in names)
                      InkWell(
                        onTap: () => Navigator.pop(ctx, name),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 14,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 15,
                                    color: colors.textPrimary,
                                  ),
                                ),
                              ),
                              Icon(
                                Icons.chevron_right,
                                size: 18,
                                color: colors.textHint,
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Divider(height: 1, color: colors.divider),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(ctx.tr('取消')),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 歌曲名行的搜索关键字：「歌名 歌手」（空格分隔，与编辑标签-在线搜索 /
  /// 搜索歌词弹框的「歌名 歌手」格式一致）。歌手原样保留插件给的分隔符
  /// （如「封茗囧菌、千月兔」）；没有歌手时就是纯歌名。
  String _songSearchKeyword(Song song) {
    final title = song.title.trim();
    final artist = song.artist.trim();
    if (artist.isEmpty) return title;
    return '$title $artist';
  }

  /// Android / Windows：点击歌曲名 / 歌手 / 专辑行时，把对应名称复制到
  /// 剪贴板（搜索跳转同时进行，互不影响）。其它平台不做复制。静默复制，
  /// 不弹提示。
  void _copyMetaValue(String text) {
    if (!Platform.isAndroid && !Platform.isWindows) return;
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: trimmed)));
  }

  /// 点歌曲名：关掉菜单和播放页，打开搜索页并自动搜索。
  void _searchFor(String query) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return;
    final context = this.context;
    final container = ProviderScope.containerOf(context, listen: false);
    Navigator.pop(context);
    // 不再强制切到歌曲的元数据来源：搜索页音源按钮当前显示哪个音源，
    // 就用哪个音源搜（与编辑标签-在线搜索 / 搜索歌词弹框的行为一致）。
    unawaited(openSearchForQuery(container, trimmed));
  }

  /// 点专辑：能拿到专辑 id 就直接打开专辑详情页（播放的是这张专辑时用来源
  /// 里记的 id，否则从插件元数据里取），否则按专辑名到「专辑」分类搜。
  void _openAlbum() {
    final album = _albumName;
    if (album == null) return;
    final context = this.context;
    final container = ProviderScope.containerOf(context, listen: false);
    final albumId = _albumIdOf(widget.song);
    Navigator.pop(context);
    if (albumId != null) {
      unawaited(
        openPlaybackSource(
          container,
          type: PlaybackSourceType.album,
          id: albumId,
          name: album,
          song: widget.song,
          // 已经停在这张专辑页时不要再把它关掉。
          toggle: false,
        ),
      );
      return;
    }
    unawaited(
      openSearchForQuery(
        container,
        album,
        tab: SearchTab.albums,
        source: widget.song.metadataSourceId,
      ),
    );
  }

  /// 歌曲数据里能拿到的专辑 id；拿不到返回 null。
  String? _albumIdOf(Song song) {
    final lx = song.lx;
    if (lx != null) {
      for (final key in const ['albumId', 'albumid']) {
        final id = (lx[key] ?? '').toString().trim();
        if (id.isNotEmpty) return id;
      }
      for (final key in const ['album', 'al']) {
        final value = lx[key];
        if (value is Map) {
          final id = (value['id'] ?? '').toString().trim();
          if (id.isNotEmpty) return id;
        }
      }
    }
    // 正在播放的这首歌就来自这张专辑的详情页：直接用播放来源里记的 id。
    final playback = PlaybackContext.instance;
    if (playback.type == PlaybackSourceType.album &&
        (playback.name ?? '').trim() == song.album.trim()) {
      final id = (playback.id ?? '').trim();
      if (id.isNotEmpty) return id;
    }
    return null;
  }

  Widget _buildActionItem({
    required ThemeColors colors,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool skipPop = false,
    Color? iconColor,
    Color? labelColor,
  }) {
    return InkWell(
      onTap: () {
        if (!skipPop) Navigator.pop(context);
        onTap();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: [
            Icon(icon, size: 22, color: iconColor ?? _colors.textSecondary),
            const SizedBox(width: AppSpacing.md),
            Text(
              label,
              style: TextStyle(
                fontSize: 15,
                color: labelColor ?? _colors.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 「桌面歌词」开关（Android 播放页「更多」）。
  ///
  /// 桌面端的开关是播放页底部那颗「词」按钮，Android 把那个位置让给了倍速，
  /// 所以放进「更多」菜单：点一下即时开关，弹层不关，方便确认状态。
  Widget _buildDesktopLyricItem(ThemeColors colors) {
    final enabled = ref.watch(
      desktopLyricSettingsProvider.select((s) => s.enable),
    );
    final sync = ref.read(desktopLyricSyncProvider.notifier);
    void toggle() {
      if (enabled) {
        unawaited(sync.disableDesktopLyric());
      } else {
        unawaited(sync.enableDesktopLyric());
      }
    }

    return InkWell(
      onTap: toggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.xs,
        ),
        child: Row(
          children: [
            Icon(Icons.lyrics_outlined, size: 22, color: _colors.textSecondary),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Text(
                context.tr('桌面歌词'),
                style: TextStyle(fontSize: 15, color: _colors.textPrimary),
              ),
            ),
            Switch(
              value: enabled,
              onChanged: (_) => toggle(),
              activeThumbColor: _colors.primary,
            ),
          ],
        ),
      ),
    );
  }

  /// 黑名单菜单项（播放页「更多」里在「歌词设置」下方）。
  ///
  /// * 没被拉黑 → 「添加到黑名单」/「歌曲添加到黑名单」+「歌手添加到黑名单」
  /// * 被歌曲黑名单拉黑 → 「从黑名单移除」（歌手也在黑名单里时顺带加入白名单）
  /// * 只被歌手黑名单拉黑 → 「将此歌曲移出黑名单」（加白名单）
  /// * 歌手在黑名单里 → 额外的「将此歌手移出黑名单」（解禁该歌手全部歌曲）
  List<Widget> _buildBlacklistItems(
    ThemeColors colors,
    BlacklistData blacklist,
  ) {
    final song = widget.song;
    final notifier = ref.read(blacklistProvider.notifier);
    final songListed = blacklist.isSongListed(song);
    final artistListed = blacklist.isArtistListed(song.artist);
    final blocked = blacklist.isBlocked(song);
    final items = <Widget>[];

    if (!blocked) {
      items.add(
        _buildActionItem(
          colors: colors,
          icon: Icons.block,
          label: context.tr(widget.compactMode ? '歌曲添加到黑名单' : '添加到黑名单'),
          onTap: () => unawaited(notifier.addSong(song)),
          iconColor: _colors.error,
        ),
      );
    } else if (songListed) {
      items.add(
        _buildActionItem(
          colors: colors,
          icon: Icons.remove_circle_outline,
          label: context.tr('从黑名单移除'),
          onTap: () => unawaited(notifier.removeSong(song)),
        ),
      );
    } else {
      // 只是被歌手黑名单拦住：把这首歌加进白名单，歌手本身仍保持拉黑。
      items.add(
        _buildActionItem(
          colors: colors,
          icon: Icons.lock_open_outlined,
          label: context.tr('将此歌曲移出黑名单'),
          onTap: () => unawaited(notifier.addToWhitelist(song)),
        ),
      );
    }

    if (artistListed) {
      items.add(
        _buildActionItem(
          colors: colors,
          icon: Icons.person_off_outlined,
          label: context.tr('将此歌手移出黑名单'),
          onTap: () => unawaited(notifier.removeArtist(song.artist)),
        ),
      );
    } else if (widget.compactMode) {
      items.add(
        _buildActionItem(
          colors: colors,
          icon: Icons.person_off,
          label: context.tr('歌手添加到黑名单'),
          onTap: () => unawaited(notifier.addArtist(song.artist)),
        ),
      );
    }

    return items;
  }

  Widget _buildFavoriteItem(ThemeColors colors) {
    return InkWell(
      onTap: () {
        Navigator.pop(context);
        _toggleFavorite();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: [
            Icon(
              _isFavorited ? Icons.favorite : Icons.favorite_border,
              size: 22,
              color: _isFavorited ? Colors.red : _colors.textSecondary,
            ),
            const SizedBox(width: AppSpacing.md),
            Text(
              context.tr(_isFavorited ? '已收藏' : '收藏'),
              style: TextStyle(
                fontSize: 15,
                color: _isFavorited ? Colors.red : _colors.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSpeedItem(ThemeColors colors) {
    return InkWell(
      onTap: () {
        Navigator.pop(context);
        _showSpeedPicker();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: [
            Icon(Icons.speed, size: 22, color: _colors.textSecondary),
            const SizedBox(width: AppSpacing.md),
            Text(
              context.tr('倍速'),
              style: TextStyle(fontSize: 15, color: _colors.textPrimary),
            ),
          ],
        ),
      ),
    );
  }

  void _showSpeedPicker() {
    unawaited(SongActionSheet.showSpeedPicker(context, ref));
  }

  /// 弹出播放速度选择（播放页的「倍速」按钮也复用这里）。
  static Future<void> showSpeedPicker(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final currentSpeed = ref.read(playbackSpeedProvider);
    // 弹层是主题色的：文字 / 图标跟随主题，不能再用固定深色主题的白字。
    final colors = ref.read(themeColorsProvider);
    const speeds = ['0.5x', '0.75x', '1.0x', '1.25x', '1.5x', '2.0x'];
    showModalBottomSheet(
      useRootNavigator: true,
      context: context,
      sheetAnimationStyle: _sheetAnimationStyle,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _ScrollableSheet(
        title: ctx.tr('播放速度'),
        children: [
          ...speeds.map((label) {
            final speed = double.parse(label.replaceAll('x', ''));
            final isSelected = currentSpeed == speed;
            return ListTile(
              leading: Icon(
                isSelected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                color: isSelected ? colors.primary : colors.textSecondary,
              ),
              title: Text(
                label,
                style: TextStyle(
                  color: isSelected ? colors.primary : colors.textPrimary,
                ),
              ),
              onTap: () {
                ref.read(playbackSpeedProvider.notifier).state = speed;
                unawaited(_persistSpeed(ref, speed));
                ref.read(audioHandlerProvider).setSpeed(speed);
                Navigator.pop(ctx);
              },
            );
          }),
        ],
      ),
    );
  }

  static Future<void> _persistSpeed(WidgetRef ref, double speed) async {
    try {
      final svc = await ref.read(settingsServiceProvider.future);
      await svc.setPlaybackSpeed(speed);
    } catch (_) {}
  }

  /// 本地歌曲专属项（播放页更多菜单）：编辑标签。
  ///
  /// 回调由播放页传入，弹层关闭后由页面去跳转。
  List<Widget> _buildLocalSongItems(ThemeColors colors) {
    return [
      if (widget.onEditTag != null)
        _buildActionItem(
          colors: colors,
          icon: Icons.edit,
          label: context.tr('编辑标签'),
          onTap: widget.onEditTag!,
        ),
    ];
  }

  /// 「搜索歌词」入口（播放页更多菜单位于「歌词设置」上方；列表页更多菜单
  /// 紧跟在「编辑标签」下方，仅本地歌曲显示）。
  ///
  /// 没有歌词时播放页会有同名按钮；这里始终提供，方便替换歌词或删除关联。
  /// 本地歌曲搜到的歌词可直接写进歌曲文件（见歌词搜索弹框的确认按钮）。
  Widget _buildSearchLyricItem(ThemeColors colors) {
    return InkWell(
      onTap: () {
        final song = widget.song;
        // 先关掉更多菜单，避免两层弹层叠在一起。当前 context 在路由退场
        // 动画结束前仍然有效，可以直接打开搜索弹层。
        Navigator.pop(context);
        unawaited(showLyricSearchSheet(context, song: song));
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: [
            Icon(Icons.search, size: 22, color: _colors.textSecondary),
            const SizedBox(width: AppSpacing.md),
            Text(
              context.tr('搜索歌词'),
              style: TextStyle(fontSize: 15, color: _colors.textSecondary),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLyricSettingsItem(ThemeColors colors) {
    return InkWell(
      onTap: () {
        // 注意：不要在这里 Navigator.pop(context)！
        // 如果先关闭 SongActionSheet，_SongActionSheetState（ConsumerState）会被 dispose，
        // 后续 _persist* 方法中任何基于 widget ref / context 的操作都会失效，
        // 偏好设置写入会静默失败。
        // 改为在当前 ActionSheet 之上再叠加一层歌词设置 BottomSheet。
        _showLyricSettings();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: [
            Icon(Icons.lyrics, size: 22, color: _colors.textSecondary),
            const SizedBox(width: AppSpacing.md),
            Text(
              context.tr('歌词设置'),
              style: TextStyle(fontSize: 15, color: _colors.textSecondary),
            ),
          ],
        ),
      ),
    );
  }

  /// 「启用桌面歌词」开关（播放页更多菜单）。
  ///
  /// 设置页不再提供这个开关，改由播放页随手开关。
  /// 「歌词设置」弹层。
  ///
  /// 原来这里的显示翻译 / 罗马音 / 模糊 / 缩放 / 居中 / Apple Music 风格
  /// 等开关都已移除（行为固定），字体相关三项直接放在这一层。
  void _showLyricSettings() {
    showModalBottomSheet(
      useRootNavigator: true,
      context: context,
      sheetAnimationStyle: _sheetAnimationStyle,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        // 使用 ProviderScope 读取/写入设置
        final container = ProviderScope.containerOf(ctx);
        return Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(ctx).viewInsets.bottom,
          ),
          child: StatefulBuilder(
            builder: (context, setSheetState) {
              // 在 StatefulBuilder 内部读取，选择器关闭后能刷新显示值。
              final family = container.read(lyricFontFamilyProvider);
              final rate = container.read(lyricFontRateProvider);
              final weight = container.read(lyricFontWeightProvider);
              return _ScrollableSheet(
                title: context.tr('歌词设置'),
                children: [
                  // 选择字体
                  _fontSettingRow(
                    context,
                    container,
                    context.tr('选择字体'),
                    _lyricFontLabel(family),
                    () {
                      _showFontFamilyPicker(context, container).then((_) {
                        // 子弹层打开期间宿主 sheet 可能已被关掉（此时
                        // StatefulBuilder 已卸载），再 setSheetState 会抛
                        // setState-after-dispose，先判存活。
                        if (!context.mounted) return;
                        setSheetState(() {});
                      });
                    },
                  ),
                  Divider(
                    height: 1,
                    indent: 16,
                    endIndent: 16,
                    color: _colors.divider,
                  ),
                  // 字体大小
                  _fontSettingRow(
                    context,
                    container,
                    context.tr('字体大小'),
                    '${(rate * 100).toInt()}%',
                    () {
                      _showFontRatePicker(context, container).then((_) {
                        if (!context.mounted) return;
                        setSheetState(() {});
                      });
                    },
                  ),
                  Divider(
                    height: 1,
                    indent: 16,
                    endIndent: 16,
                    color: _colors.divider,
                  ),
                  // 字重
                  _fontSettingRow(
                    context,
                    container,
                    context.tr('字重'),
                    '$weight',
                    () {
                      _showFontWeightPicker(context, container).then((_) {
                        if (!context.mounted) return;
                        setSheetState(() {});
                      });
                    },
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }

  /// 歌词字体的显示名。
  String _lyricFontLabel(String family) {
    const map = {'': '系统默认', 'lyricfont': '阿里巴巴圆润体'};
    final label = map[family];
    if (label != null) return label;
    for (final font in AppFontManager.bundledFonts) {
      if (font.family == family) return font.label;
    }
    return family;
  }

  Widget _fontSettingRow(
    BuildContext ctx,
    ProviderContainer c,
    String title,
    String value,
    VoidCallback onTap,
  ) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyle(fontSize: 15, color: _colors.textPrimary),
              ),
            ),
            Text(
              value,
              style: TextStyle(fontSize: 13, color: _colors.textSecondary),
            ),
            const SizedBox(width: 4),
            Icon(Icons.chevron_right, size: 18, color: _colors.textSecondary),
          ],
        ),
      ),
    );
  }

  Future<void> _showFontFamilyPicker(
    BuildContext ctx,
    ProviderContainer container,
  ) {
    final fonts = ['系统默认', '阿里巴巴圆润体'];
    final current = container.read(lyricFontFamilyProvider);
    final map = {'': '系统默认', 'lyricfont': '阿里巴巴圆润体'};
    final revMap = {'系统默认': '', '阿里巴巴圆润体': 'lyricfont'};
    // 「设置 - 外观设置 - 应用字体」里导入的字体也出现在字体列表中。
    final importedFonts = container.read(appFontsProvider);
    for (final font in importedFonts) {
      if (map.containsKey(font.family)) continue;
      fonts.add(font.family);
      map[font.family] = font.family;
      revMap[font.family] = font.family;
    }
    // 随安装包内置的字体（思源宋体 / 方正兰亭黑）。
    for (final font in AppFontManager.bundledFonts) {
      if (map.containsKey(font.family)) continue;
      fonts.add(font.label);
      map[font.family] = font.label;
      revMap[font.label] = font.family;
    }
    final currentLabel = map[current] ?? '系统默认';

    return showModalBottomSheet(
      useRootNavigator: true,
      context: ctx,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx2) => _ScrollableSheet(
        title: ctx2.tr('选择字体'),
        children: [
          ...fonts.map(
            (f) => ListTile(
              title: Text(
                ctx2.tr(f),
                style: TextStyle(
                  color: f == currentLabel
                      ? AppColors.primary
                      : _colors.textPrimary,
                ),
              ),
              trailing: f == currentLabel
                  ? const Icon(Icons.check, size: 18, color: AppColors.primary)
                  : null,
              onTap: () async {
                final val = revMap[f]!;
                container.read(lyricFontFamilyProvider.notifier).state = val;
                await _persistStringSetting(
                  container,
                  lyricFontFamilyProvider,
                  val,
                  (s) => s.setLyricFontFamily(val),
                );
                if (ctx2.mounted) Navigator.pop(ctx2);
              },
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showFontRatePicker(
    BuildContext ctx,
    ProviderContainer container,
  ) {
    return showModalBottomSheet(
      useRootNavigator: true,
      context: ctx,
      sheetAnimationStyle: _sheetAnimationStyle,
      backgroundColor: Colors.transparent,
      builder: (ctx2) {
        return Container(
          decoration: BoxDecoration(
            // 跟随主题：原来写死深色，浅色主题下这块底和外层白色弹层对不上。
            color: _colors.dialogSurface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          ),
          child: StatefulBuilder(
            builder: (context, setState) {
              final c2 = ProviderScope.containerOf(context);
              final rate = c2.read(lyricFontRateProvider);
              return _ScrollableSheet(
                title: context.tr('字体大小'),
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        Text(
                          '${(rate * 100).toInt()}%',
                          style: TextStyle(
                            fontSize: 14,
                            color: _colors.textPrimary,
                          ),
                        ),
                        Expanded(
                          child: Slider(
                            value: rate,
                            min: 0.5,
                            max: 2.0,
                            divisions: 15,
                            activeColor: AppColors.primary,
                            onChanged: (v) {
                              // 拖动过程中只改内存，不落盘：
                              // onChanged 每帧触发，逐次重写整个设置文件太浪费。
                              c2.read(lyricFontRateProvider.notifier).state = v;
                              setState(() {});
                            },
                            onChangeEnd: (v) async {
                              await _persistDoubleSetting(
                                container,
                                lyricFontRateProvider,
                                v,
                                (s) => s.setLyricFontRate(v),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }

  Future<void> _showFontWeightPicker(
    BuildContext ctx,
    ProviderContainer container,
  ) {
    final weights = ['400 正常', '500 中等', '600 半粗', '700 粗', '800 特粗', '900 黑'];

    return showModalBottomSheet(
      useRootNavigator: true,
      context: ctx,
      sheetAnimationStyle: _sheetAnimationStyle,
      backgroundColor: Colors.transparent,
      builder: (ctx2) => Container(
        decoration: BoxDecoration(
          color: _colors.dialogSurface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        ),
        child: SafeArea(
          child: StatefulBuilder(
            builder: (context, setState) {
              final c2 = ProviderScope.containerOf(context);
              final current = c2.read(lyricFontWeightProvider);
              return SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(height: 8),
                    Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: _colors.divider,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      context.tr('字重'),
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: _colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    ...weights.map((w) {
                      final v = int.parse(w.split(' ')[0]);
                      return ListTile(
                        title: Text(
                          context.tr(w),
                          style: TextStyle(
                            color: v == current
                                ? AppColors.primary
                                : _colors.textPrimary,
                          ),
                        ),
                        trailing: v == current
                            ? const Icon(
                                Icons.check,
                                size: 18,
                                color: AppColors.primary,
                              )
                            : null,
                        onTap: () async {
                          container
                                  .read(lyricFontWeightProvider.notifier)
                                  .state =
                              v;
                          await _persistIntSetting(
                            container,
                            lyricFontWeightProvider,
                            v,
                            (s) => s.setLyricFontWeight(v),
                          );
                          if (ctx2.mounted) {
                            setState(() {});
                            Navigator.pop(ctx2);
                          }
                        },
                      );
                    }),
                    const SizedBox(height: 16),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Future<void> _persistStringSetting(
    ProviderContainer c,
    StateProvider<String> p,
    String v,
    Future<void> Function(SettingsService svc) saveFn,
  ) async {
    c.read(p.notifier).state = v;
    try {
      final svc = await c.read(settingsServiceProvider.future);
      await saveFn(svc);
      if (kDebugMode) {
        debugPrint('[Settings] saved String ${p.name ?? p.runtimeType} = "$v"');
      }
    } catch (e) {
      debugPrint('[Settings] persistString error: $e');
    }
  }

  Future<void> _persistDoubleSetting(
    ProviderContainer c,
    StateProvider<double> p,
    double v,
    Future<void> Function(SettingsService svc) saveFn,
  ) async {
    c.read(p.notifier).state = v;
    try {
      final svc = await c.read(settingsServiceProvider.future);
      await saveFn(svc);
      if (kDebugMode) {
        debugPrint('[Settings] saved Double ${p.name ?? p.runtimeType} = $v');
      }
    } catch (e) {
      debugPrint('[Settings] persistDouble error: $e');
    }
  }

  Future<void> _persistIntSetting(
    ProviderContainer c,
    StateProvider<int> p,
    int v,
    Future<void> Function(SettingsService svc) saveFn,
  ) async {
    c.read(p.notifier).state = v;
    try {
      final svc = await c.read(settingsServiceProvider.future);
      await saveFn(svc);
      if (kDebugMode) {
        debugPrint('[Settings] saved Int ${p.name ?? p.runtimeType} = $v');
      }
    } catch (e) {
      debugPrint('[Settings] persistInt error: $e');
    }
  }

  void _appendToQueue() {
    ref.read(playbackControllerProvider.notifier).appendToQueue([widget.song]);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('已加入播放列表')),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  /// 「下一首播放」：把当前歌曲插到播放队列中「正在播放的那一首」之后。
  ///
  /// 播放队列**不会**被替换，也不会立刻切歌；只有队列为空（没有任何正在
  /// 播放的歌曲）时才直接开始播放它。语义对齐 MusicFree 的
  /// `TrackPlayer.addNext`（`add(item, currentIndex + 1)`）。
  Future<void> _playNext() async {
    // 先取好 messenger / 文案：_buildActionItem 会先 pop 掉本弹层，
    // await 之后 context 已失效，不能再用它去找 ScaffoldMessenger。
    final messenger = ScaffoldMessenger.of(context);
    final message = context.tr('已添加到下一首播放');

    final playback = ref.read(playbackControllerProvider);
    final willAutoPlay = playback.queue.isEmpty || playback.currentSong == null;

    await ref.read(playbackControllerProvider.notifier).insertNext([
      widget.song,
    ]);

    // 队列原本为空 → insertNext 直接开始播放了，无需再提示「已添加」。
    if (willAutoPlay) return;
    messenger.showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  void _toggleFavorite() {
    // 成功与否都不弹提示：按钮本身的实心 / 空心状态就是反馈，失败由
    // playlistsProvider 自己报错。
    if (_isFavorited) {
      ref
          .read(playlistsProvider.notifier)
          .removeSongFromPlaylist('__favorites__', widget.song.id);
    } else {
      ref
          .read(playlistsProvider.notifier)
          .addSongToPlaylist('__favorites__', widget.song);
    }
    _checkFavorited();
  }

  void _download() {
    final song = widget.song;
    if (song.source == 'difm') {
      // 电台歌曲不选音质：先关掉动作面板，再按当前地址直接下载。
      final navContext = Navigator.of(context, rootNavigator: true).context;
      if (mounted) Navigator.pop(context);
      SongActionSheet.startDirectDownload(navContext, song);
      return;
    }
    _showQualityDialog();
  }

  void _showQualityDialog() {
    SongActionSheet.showDownloadQualityPicker(context, widget.song);
  }

  void _showAddToPlaylist(
    ThemeColors colors,
    AsyncValue<List<Playlist>> playlistsAsync,
  ) {
    // Save song reference BEFORE any pops (widget becomes invalid after pop).
    final targetSong = widget.song;
    playlistsAsync.when(
      data: (_) {
        // Save root navigator context BEFORE popping (after pop the widget context becomes invalid).
        final navContext = Navigator.of(context, rootNavigator: true).context;
        // Pop SongActionSheet first
        if (mounted) Navigator.pop(context);
        // navContext remains valid because it's from the root navigator.
        final bottomPadding = MediaQuery.of(navContext).padding.bottom;
        showModalBottomSheet(
          useRootNavigator: true,
          context: navContext,
          sheetAnimationStyle: _sheetAnimationStyle,
          backgroundColor: Colors.transparent,
          builder: (ctx) => Consumer(
            builder: (ctx, sheetRef, _) {
              final themeColors = sheetRef.watch(themeColorsProvider);
              // 监听 provider：在「新增歌单」弹窗里新建 / 删除歌单后立即刷新。
              final currentPlaylists =
                  sheetRef.watch(playlistsProvider).valueOrNull ??
                  const <Playlist>[];
              final playlistList = currentPlaylists
                  .where((p) => p.id != '__favorites__')
                  .toList();
              // 只能用弹层自己的 [sheetRef] 取色：这里的 State 已经随着歌曲
              // 菜单 pop 被销毁，再走 `_colors`（`ref.read`）会在弹层重建时
              // 抛「Cannot use ref after dispose」，整块内容变成空白灰框。
              return Container(
                decoration: BoxDecoration(
                  // 底色跟随主题：原来写死深色，浅色主题下弹框是黑的、文字是
                  // 主题的深色字，糊成一团。
                  color: themeColors.dialogSurface,
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(16),
                  ),
                ),
                child: SafeArea(
                  top: false,
                  child: Padding(
                    padding: EdgeInsets.only(bottom: bottomPadding + 16),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(height: AppSpacing.md),
                          Container(
                            width: 40,
                            height: 4,
                            decoration: BoxDecoration(
                              color: themeColors.divider,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          const SizedBox(height: AppSpacing.md),
                          Text(
                            ctx.tr('添加到歌单'),
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: themeColors.textPrimary,
                            ),
                          ),
                          const SizedBox(height: AppSpacing.sm),
                          CreatePlaylistTile(colors: themeColors),
                          if (playlistList.isEmpty)
                            Padding(
                              padding: const EdgeInsets.all(AppSpacing.xl),
                              child: Text(
                                ctx.tr('暂无歌单'),
                                style: TextStyle(color: themeColors.textHint),
                              ),
                            )
                          else
                            ...playlistList.map<Widget>(
                              (Playlist playlist) => ListTile(
                                leading: Icon(
                                  Icons.queue_music,
                                  color: themeColors.textSecondary,
                                ),
                                title: Text(
                                  playlist.name,
                                  style: TextStyle(
                                    color: themeColors.textPrimary,
                                  ),
                                ),
                                trailing: Text(
                                  ctx.tr('${playlist.songCount}首'),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: themeColors.textHint,
                                  ),
                                ),
                                onTap: () async {
                                  // 转换文案需在 pop 之前捕获（ctx 在 pop 后失效）
                                  final addedMsg = ctx.tr(
                                    '已添加到"${playlist.name}"',
                                  );
                                  final existsMsg = ctx.tr(
                                    '歌曲已在歌单"${playlist.name}"中',
                                  );
                                  final failMsg = ctx.tr('添加到歌单失败');
                                  Navigator.pop(ctx);
                                  // Save messenger and container BEFORE any async gap.
                                  // navContext is the root navigator context which remains valid
                                  // across the entire app lifecycle.
                                  // ignore: use_build_context_synchronously
                                  final messenger = ScaffoldMessenger.of(
                                    navContext,
                                  );
                                  // ignore: use_build_context_synchronously
                                  final container = ProviderScope.containerOf(
                                    navContext,
                                  );
                                  final notifier = container.read(
                                    playlistsProvider.notifier,
                                  );
                                  try {
                                    final added = await notifier
                                        .addSongToPlaylist(
                                          playlist.id,
                                          targetSong,
                                        );
                                    if (added) {
                                      messenger.showSnackBar(
                                        SnackBar(
                                          content: Text(addedMsg),
                                          duration: const Duration(seconds: 2),
                                        ),
                                      );
                                    } else {
                                      messenger.showSnackBar(
                                        SnackBar(
                                          content: Text(existsMsg),
                                          duration: const Duration(seconds: 2),
                                        ),
                                      );
                                    }
                                  } catch (e) {
                                    messenger.showSnackBar(
                                      SnackBar(
                                        content: Text(failMsg),
                                        duration: const Duration(seconds: 2),
                                        backgroundColor: Colors.red,
                                      ),
                                    );
                                  }
                                },
                              ),
                            ),
                          const SizedBox(height: AppSpacing.lg),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
      loading: () {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(context.tr('加载歌单中...')),
              duration: const Duration(seconds: 1),
            ),
          );
        }
      },
      error: (_, __) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(context.tr('加载歌单失败')),
              duration: const Duration(seconds: 2),
            ),
          );
        }
      },
    );
  }
}
