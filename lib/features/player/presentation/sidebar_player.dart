import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/app_routes.dart';
import '../../../core/router/app_router.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../../../shared/widgets/default_cover_image.dart';
import '../../../shared/widgets/marquee_text.dart';
import '../../../shared/widgets/music_cover_image.dart';
import '../../../shared/widgets/fallback_cover_image.dart';
import '../../plugin/application/plugin_providers.dart';
import '../../../shared/widgets/source_badge.dart';
import '../../library/domain/models/recently_played.dart';
import '../../radio/application/radio_session.dart';
import '../application/playback_context.dart';
import '../application/playback_controller.dart';
import '../application/root_overlay_tracker.dart';
import '../domain/models/song.dart';
import 'playback_source_navigation.dart';
import 'widgets/play_queue_sheet.dart';

/// 桌面端左侧导航栏底部的播放器。
///
/// 布局（自上而下）：
/// 1. 大封面（点击打开全屏播放页）
/// 2. 曲名（居中显示）
/// 3. 播放进度条（可点击 / 拖动调整进度）
/// 4. 歌曲总时长
/// 5. 播放控件（上一首 / 播放暂停 / 下一首 / 播放队列）
///
/// 该组件渲染在 Router 之外（导航栏属于根布局），因此跳转与播放队列弹窗
/// 都通过全局 [appRouter] / 根 Overlay 的 context 完成。
class SidebarPlayer extends ConsumerWidget {
  const SidebarPlayer({super.key});

  /// 封面边长（固定值，避免在无界高度下计算出异常尺寸）。
  static const double _coverSize = 150;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = ref.watch(themeColorsProvider);
    // 与 MiniPlayer 一致：曲目字段（封面 / 歌词等）被精准匹配更新后，
    // Song 的 == 只比较 id，因此借助 identity provider 触发重建。
    ref.watch(currentSongIdentityProvider);
    final song = ref.read(playbackControllerProvider).currentSong;
    if (song == null) return const SizedBox.shrink();

    final isPlaying = ref.watch(
      playbackControllerProvider.select((s) => s.isPlaying),
    );
    final isLoading = ref.watch(
      playbackControllerProvider.select((s) => s.isLoading),
    );
    final controller = ref.read(playbackControllerProvider.notifier);
    // 电台模式：队列由电台接管，「播放列表」「上一首」不可用。
    final radioMode = ref.watch(radioModeProvider);

    // 侧边栏宽度固定，系统大字体时容易把布局撑破，这里限制文本缩放上限。
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      // 侧边栏背景由外层 Container 绘制，这里用透明 Material 承载
      // InkWell / IconButton 的水波纹，避免水波纹被背景色盖住。
      child: Material(
        type: MaterialType.transparency,
        child: Container(
          // 底部留白加倍，让播放器与窗口底边保持更舒适的距离。
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 20),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: colors.divider.withValues(alpha: 0.3),
                width: 0.5,
              ),
            ),
          ),
          // 播放器整体高度固定：主轴使用 min，避免在无界高度下被拉伸，
          // 否则会顶掉上方的导航项。
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildCover(context, ref, colors, song),
              const SizedBox(height: AppSpacing.sm),
              _buildSongTitle(context, colors, song, isPlaying: isPlaying),
              const SizedBox(height: AppSpacing.xs),
              const _SidebarProgressSection(),
              const SizedBox(height: 2),
              _buildControls(
                ref,
                colors,
                controller,
                isPlaying: isPlaying,
                isLoading: isLoading,
                radioMode: radioMode,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 封面：点击打开 / 关闭全屏播放页；右上角显示本次播放的来源标签。
  Widget _buildCover(
    BuildContext context,
    WidgetRef ref,
    ThemeColors colors,
    Song song,
  ) {
    return Center(
      child: GestureDetector(
        onTap: () {
          // 播放详情页已打开：再次点击封面直接关闭；否则打开。
          //
          // 根级路由的开关状态必须查登记表：StatefulShellRoute 下
          // `currentConfiguration.uri` 对根级路由的压栈反映不可靠（可能仍
          // 显示分支内的地址），按路由路径判断会导致重复推入播放详情页。
          if (RootOverlayTracker.instance.isCovered) {
            // 盖在最上面的是歌词 / 标签编辑页时，先关它（相当于点一次返回）；
            // 是播放详情页本身则关闭详情页。
            RootOverlayTracker.instance.willPopTop();
            appRouter.pop();
            return;
          }
          appRouter.push(AppRoutes.fullPlayer);
        },
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(
            width: _coverSize,
            height: _coverSize,
            child: Stack(
              children: [
                Positioned.fill(
                  child: Container(
                    color: colors.surfaceVariant,
                    child: _buildCoverImage(colors, song, ref),
                  ),
                ),
                Positioned(
                  top: 6,
                  right: 6,
                  // 来源变化时就地刷新标签（例如从另一个歌单重播同一首歌）。
                  child: ListenableBuilder(
                    listenable: PlaybackContext.instance,
                    builder: (context, _) =>
                        _buildSourceBadge(context, ref, colors, song),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 当前播放来源标签；未知来源不显示。
  Widget _buildSourceBadge(
    BuildContext context,
    WidgetRef ref,
    ThemeColors colors,
    Song song,
  ) {
    final ctx = PlaybackContext.instance;
    if (ctx.type == PlaybackSourceType.unknown) {
      return const SizedBox.shrink();
    }
    final clickable = switch (ctx.type) {
      PlaybackSourceType.playlist ||
      PlaybackSourceType.rank ||
      PlaybackSourceType.album ||
      PlaybackSourceType.artist => true,
      _ => false,
    };
    return SourceBadge(
      type: ctx.type,
      colors: colors,
      onTap: clickable ? () => _openSource(ref, song) : null,
    );
  }

  /// 打开当前歌曲的来源页：歌单（含我的收藏）/ 榜单 / 专辑 / 作者。
  Future<void> _openSource(WidgetRef ref, Song song) async {
    // 点击后可能马上切歌，先把来源快照下来。
    final ctx = PlaybackContext.instance;
    await openPlaybackSource(
      ProviderScope.containerOf(ref.context, listen: false),
      type: ctx.type,
      id: ctx.id,
      name: ctx.name,
      sourceMeta: ctx.sourceMeta,
      song: song,
    );
  }

  Widget _buildCoverImage(ThemeColors colors, Song song, WidgetRef ref) {
    // 优先使用 coverUrl（精准匹配后的在线封面），再回退到设备本地封面。
    // 插件歌曲的 coverUrl 可能是空地址（歌单 / 榜单歌曲只有 id）或失效地址，
    // FallbackCoverImage 会在缺失 / 加载失败时自动 getPic 补地址
    // （与歌曲列表项一致的自愈策略）。
    //
    // 取图过程中用音符占位（与原先一致，不显示封面）；只有确认取不到封面
    // 时才换成内置默认封面。
    final placeholder = Icon(Icons.music_note, size: 32, color: colors.primary);
    const noCover = DefaultCoverImage();
    if (!song.isLocal) {
      return FallbackCoverImage(
        key: ValueKey('sidebar_cover_img_${song.id}'),
        song: song,
        url: song.coverUrl,
        sourceManager: ref.read(musicSourceManagerProvider),
        fit: BoxFit.cover,
        placeholder: placeholder,
        errorWidget: noCover,
      );
    }
    if (song.mediaStoreId != null || song.isLocal) {
      return MusicCoverImage(
        key: ValueKey('sidebar_cover_img_${song.id}'),
        songId: song.id,
        filePath: song.filePath,
        allowFileFallback: true,
        mediaStoreId: song.mediaStoreId,
        fit: BoxFit.cover,
        placeholder: placeholder,
        errorWidget: noCover,
      );
    }
    return noCover;
  }

  /// 曲名：居中显示。Windows 用省略号截断，其它平台过长时滚动。
  Widget _buildSongTitle(
    BuildContext context,
    ThemeColors colors,
    Song song, {
    required bool isPlaying,
  }) {
    return SizedBox(
      height: 22,
      child: Align(
        alignment: Alignment.center,
        child: MarqueeText(
          text: song.title,
          textAlign: TextAlign.center,
          // Windows 侧栏不滚动：超出部分用省略号（用户习惯），也省掉一个
          // 永不结束的动画——侧栏是全局常驻的，它一动引擎就一直在出帧。
          allowScroll: !Platform.isWindows,
          // 暂停时不滚动：跑马灯是永不结束的动画，开着就等于强制引擎一直
          // 60fps 出帧，空闲时 CPU 不可能掉下来（侧栏是全局常驻的）。
          animate: isPlaying,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: colors.textPrimary,
          ),
        ),
      ),
    );
  }

  /// 播放控件。
  Widget _buildControls(
    WidgetRef ref,
    ThemeColors colors,
    PlaybackController controller, {
    required bool isPlaying,
    required bool isLoading,
    required bool radioMode,
  }) {
    // 电台模式下不可用的按钮：置灰（图标颜色是显式传入的，IconButton 的
    // disabledColor 不会生效，需要自己调淡）。
    final disabledColor = colors.textSecondary.withValues(alpha: 0.3);
    return Row(
      children: [
        _buildIconButton(
          icon: Icons.skip_previous,
          size: 22,
          color: radioMode ? disabledColor : colors.textSecondary,
          onPressed: radioMode ? null : () => controller.previous(),
        ),
        _buildIconButton(
          size: 26,
          color: colors.textPrimary,
          // 加载中也保持可点：点一下取消这次加载（转圈时按钮不是死的）。
          onPressed: isLoading
              ? () => controller.cancelLoading()
              : () => controller.togglePlayPause(),
          // 切换歌曲时显示加载动画；图标与动画都放在同样大小的方框里，
          // 避免加载动画出现 / 消失时按钮高度变化、整个播放控件上下跳动。
          iconWidget: SizedBox(
            width: 26,
            height: 26,
            child: isLoading
                ? Center(
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: colors.textPrimary,
                      ),
                    ),
                  )
                : Icon(
                    isPlaying ? Icons.pause : Icons.play_arrow,
                    size: 26,
                    color: colors.textPrimary,
                  ),
          ),
        ),
        _buildIconButton(
          icon: Icons.skip_next,
          size: 22,
          color: colors.textSecondary,
          onPressed: () => controller.next(),
        ),
        _buildIconButton(
          icon: Icons.queue_music,
          size: 22,
          color: radioMode ? disabledColor : colors.textSecondary,
          onPressed: radioMode ? null : () => _showQueue(ref, controller),
        ),
      ],
    );
  }

  Widget _buildIconButton({
    IconData? icon,
    Widget? iconWidget,
    required double size,
    required Color color,
    required VoidCallback? onPressed,
  }) {
    return Expanded(
      child: IconButton(
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
        icon: iconWidget ?? Icon(icon, size: size, color: color),
        onPressed: onPressed,
      ),
    );
  }

  /// 播放队列面板需要挂在根 Navigator 上；侧边栏位于 Router 之外，
  /// 取根 Navigator 的 Overlay context 作为宿主。
  void _showQueue(WidgetRef ref, PlaybackController controller) {
    final sheetContext =
        appRouter.routerDelegate.navigatorKey.currentState?.overlay?.context;
    if (sheetContext == null) return;
    showPlayQueueSheet(
      sheetContext,
      playbackState: ref.read(playbackControllerProvider),
      controller: controller,
    );
  }

  /// 格式化时长：mm:ss（超过一小时显示 h:mm:ss）。
  static String _formatDuration(Duration duration) {
    if (duration <= Duration.zero) return '--:--';
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    final mm = minutes.toString().padLeft(2, '0');
    final ss = seconds.toString().padLeft(2, '0');
    if (hours > 0) return '$hours:$mm:$ss';
    return '$mm:$ss';
  }
}

/// 进度条区域：独立成 ConsumerWidget。
///
/// position 每 200ms 变一次，把 position 的 watch 收进这个小 subtree，
/// 重建就只发生在进度条 + 总时长文本上，不再带动整块侧栏（封面、曲名、
/// 播放按钮）每 200ms 跟着刷一遍（与全屏播放页把歌词子树隔离出去同理）。
class _SidebarProgressSection extends ConsumerWidget {
  const _SidebarProgressSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = ref.watch(themeColorsProvider);
    final controller = ref.read(playbackControllerProvider.notifier);
    final duration = ref.watch(
      playbackControllerProvider.select((s) => s.duration),
    );
    final position = ref.watch(
      playbackControllerProvider.select((s) => s.position),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SidebarProgressBar(
          duration: duration,
          position: position,
          colors: colors,
          onSeek: (target) => controller.seek(target),
        ),
        // 歌曲总时长（不再显示剩余时间）。
        // 切换歌曲的加载窗口里时长还没拿到（duration == 0），此时不显示，
        // 避免露出「--:--」；maintainSize 保留占位，时长到位时布局不会跳。
        Visibility(
          visible: duration > Duration.zero,
          maintainState: true,
          maintainAnimation: true,
          maintainSize: true,
          child: Padding(
            padding: const EdgeInsets.only(right: 2, top: 2),
            child: Text(
              SidebarPlayer._formatDuration(duration),
              textAlign: TextAlign.right,
              style: TextStyle(fontSize: 11, color: colors.textHint),
            ),
          ),
        ),
      ],
    );
  }
}

/// 侧边栏播放进度条。
///
/// 自绘（不使用 Slider）：拖动时显示本地进度，松手后才真正跳转；
/// 高度固定为 16，避免在无界高度下把布局撑开。
class _SidebarProgressBar extends StatefulWidget {
  const _SidebarProgressBar({
    required this.duration,
    required this.position,
    required this.colors,
    required this.onSeek,
  });

  final Duration duration;
  final Duration position;
  final ThemeColors colors;
  final void Function(Duration target) onSeek;

  @override
  State<_SidebarProgressBar> createState() => _SidebarProgressBarState();
}

class _SidebarProgressBarState extends State<_SidebarProgressBar> {
  /// 拖动中的进度（毫秒），为空时跟随播放进度。
  double? _dragValue;

  static const double _barHeight = 16;
  static const double _trackHeight = 4;
  static const double _thumbSize = 10;

  @override
  Widget build(BuildContext context) {
    final totalMs = widget.duration.inMilliseconds;
    final maxMs = totalMs > 0 ? totalMs.toDouble() : 1.0;
    final currentMs =
        _dragValue ??
        widget.position.inMilliseconds.clamp(0, totalMs).toDouble();
    final ratio = (currentMs / maxMs).clamp(0.0, 1.0);
    final colors = widget.colors;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : 0.0;
        final thumbLeft = (width * ratio - _thumbSize / 2).clamp(
          0.0,
          (width - _thumbSize).clamp(0.0, double.infinity),
        );

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (details) =>
              _preview(details.localPosition.dx, width, totalMs),
          onTapUp: (_) => _commit(),
          onHorizontalDragStart: (details) =>
              _preview(details.localPosition.dx, width, totalMs),
          onHorizontalDragUpdate: (details) =>
              _preview(details.localPosition.dx, width, totalMs),
          onHorizontalDragEnd: (_) => _commit(),
          child: SizedBox(
            height: _barHeight,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                // 轨道
                Positioned(
                  left: 0,
                  right: 0,
                  top: (_barHeight - _trackHeight) / 2,
                  height: _trackHeight,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      // 未播放部分：主题色 10% 底。
                      color: colors.primary.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(_trackHeight / 2),
                    ),
                  ),
                ),
                // 已播放部分
                Positioned(
                  left: 0,
                  top: (_barHeight - _trackHeight) / 2,
                  height: _trackHeight,
                  width: width * ratio,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.primary,
                      borderRadius: BorderRadius.circular(_trackHeight / 2),
                    ),
                  ),
                ),
                // 滑块
                Positioned(
                  left: thumbLeft,
                  top: (_barHeight - _thumbSize) / 2,
                  width: _thumbSize,
                  height: _thumbSize,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.primary,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 拖动 / 点击时更新本地进度（不立即跳转）。
  void _preview(double dx, double width, int totalMs) {
    if (totalMs <= 0 || width <= 0) return;
    final ratio = (dx / width).clamp(0.0, 1.0);
    setState(() => _dragValue = ratio * totalMs);
  }

  /// 松手后真正跳转。
  void _commit() {
    final value = _dragValue;
    if (value == null) return;
    setState(() => _dragValue = null);
    widget.onSeek(Duration(milliseconds: value.round()));
  }
}
