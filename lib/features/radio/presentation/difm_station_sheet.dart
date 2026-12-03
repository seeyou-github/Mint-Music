import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/l10n.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_surface.dart';
import '../../../core/theme/theme_provider.dart';
import '../../../shared/services/image_picker_service.dart';
import '../../../shared/widgets/music_cover_image.dart';
import '../application/difm_providers.dart';

/// 从底部向上弹出的 DI.FM 频道选择弹层。
///
/// 样式参考发现页「更多分类」：固定高度、圆角顶、弹出/收起有动画。
Future<void> showDifmStationSheet(BuildContext context, ThemeColors colors) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useRootNavigator: true,
    sheetAnimationStyle: const AnimationStyle(
      duration: Duration(milliseconds: 220),
      reverseDuration: Duration(milliseconds: 180),
    ),
    backgroundColor: colors.dialogSurface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.xl)),
    ),
    builder: (_) => const DifmStationSheet(),
  );
}

/// 封面没拿到时的兜底弹框：重试网络获取，或让用户手动传一张。
Future<void> showDifmCoverFallbackDialog(
  BuildContext context,
  ThemeColors colors,
) async {
  final action = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: colors.dialogSurface,
      title: Text(
        context.tr('频道封面获取失败'),
        style: TextStyle(fontSize: 16, color: colors.textPrimary),
      ),
      content: Text(
        context.tr('可以重试网络获取，或手动选择一张图片作为封面。'),
        style: TextStyle(fontSize: 14, color: colors.textSecondary),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, 'cancel'),
          child: Text(
            context.tr('取消'),
            style: TextStyle(color: colors.textHint),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, 'manual'),
          child: Text(
            context.tr('手动上传'),
            style: TextStyle(color: colors.primary),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, 'retry'),
          child: Text(
            context.tr('重试'),
            style: TextStyle(color: colors.primary),
          ),
        ),
      ],
    ),
  );
  if (action == null || action == 'cancel' || !context.mounted) return;
  final ref = ProviderScope.containerOf(context);
  final controller = ref.read(difmSelectionProvider.notifier);
  if (action == 'retry') {
    await controller.retryCover();
    return;
  }
  final picked = await pickImageFile(dialogTitle: context.tr('选择频道封面'));
  final path = picked?.path;
  if (path == null || path.isEmpty) return;
  await controller.setManualCover(path);
}

class DifmStationSheet extends ConsumerStatefulWidget {
  const DifmStationSheet({super.key});

  @override
  ConsumerState<DifmStationSheet> createState() => _DifmStationSheetState();
}

class _DifmStationSheetState extends ConsumerState<DifmStationSheet> {
  final _searchController = TextEditingController();
  String _query = '';
  String? _categoryKey;
  bool _busy = false;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    final channels = ref.watch(difmChannelsProvider);
    final categories = ref.watch(difmCategoriesProvider);
    final tracks = ref.watch(difmNowPlayingProvider).valueOrNull ?? const {};
    final currentKey = ref.watch(currentDifmChannelProvider);
    final height = MediaQuery.sizeOf(context).height * 0.75;

    return SizedBox(
      height: height,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              12,
              AppSpacing.md,
              4,
            ),
            child: Row(
              children: [
                Icon(Icons.radio, size: 20, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.tr('切换 DI.FM 电台'),
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: colors.textPrimary,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: Icon(Icons.close, color: colors.textSecondary),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.lg,
              vertical: 4,
            ),
            child: TextField(
              controller: _searchController,
              onChanged: (value) => setState(() => _query = value.trim()),
              style: TextStyle(fontSize: 14, color: colors.textPrimary),
              decoration: InputDecoration(
                hintText: context.tr('搜索频道名'),
                hintStyle: TextStyle(fontSize: 14, color: colors.textHint),
                prefixIcon: Icon(
                  Icons.search,
                  size: 18,
                  color: colors.textHint,
                ),
                filled: true,
                fillColor: colors.dialogSurfaceVariant,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          _buildCategoryBar(colors, categories.valueOrNull ?? const []),
          const Divider(height: 1),
          Expanded(
            child: channels.when(
              data: (list) {
                final query = _query.toLowerCase();
                final selected = _categoryKey;
                final visible = list
                    .where((channel) {
                      final matchesQuery =
                          query.isEmpty ||
                          channel.name.toLowerCase().contains(query) ||
                          channel.key.toLowerCase().contains(query);
                      if (!matchesQuery) return false;
                      if (selected == null) return true;
                      final category = categories.valueOrNull?.where(
                        (e) => e.key == selected,
                      );
                      if (category == null || category.isEmpty) return true;
                      return category.first.channelIds.contains(channel.id) ||
                          channel.categoryIds.contains(category.first.id);
                    })
                    .toList(growable: false);
                if (visible.isEmpty) {
                  return Center(
                    child: Text(
                      context.tr('没有匹配的频道'),
                      style: TextStyle(
                        fontSize: 14,
                        color: colors.textSecondary,
                      ),
                    ),
                  );
                }
                return ListView.separated(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.md,
                    4,
                    AppSpacing.md,
                    AppSpacing.xl,
                  ),
                  itemCount: visible.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 2),
                  itemBuilder: (context, index) => _buildChannelTile(
                    colors,
                    visible[index],
                    tracks,
                    currentKey,
                  ),
                );
              },
              loading: () => Center(
                child: CircularProgressIndicator(color: colors.primary),
              ),
              error: (error, _) => Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      context.tr('频道列表加载失败：$error'),
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: colors.error),
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton(
                      onPressed: () => ref.invalidate(difmChannelsProvider),
                      child: Text(context.tr('重试')),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoryBar(ThemeColors colors, List<DifmCategory> categories) {
    final visible = categories.where((e) => e.channelIds.isNotEmpty).toList();
    if (visible.isEmpty) return const SizedBox(height: 4);
    return SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
        itemCount: visible.length + 1,
        separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.sm),
        itemBuilder: (context, index) {
          final key = index == 0 ? null : visible[index - 1].key;
          final name = index == 0
              ? context.tr('全部')
              : context.tr(visible[index - 1].name);
          final selected = _categoryKey == key;
          return GestureDetector(
            onTap: () => setState(() => _categoryKey = key),
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: selected
                      ? activeChipColor(colors)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  name,
                  style: TextStyle(
                    fontSize: 13,
                    color: selected ? colors.primary : colors.textSecondary,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildChannelTile(
    ThemeColors colors,
    DifmChannel channel,
    Map<String, DifmTrack> tracks,
    String? currentKey,
  ) {
    final playing = currentKey == channel.key;
    final track = tracks[channel.key];
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: SizedBox(
          width: 44,
          height: 44,
          child: channel.coverUrl.isEmpty
              ? Icon(Icons.radio, color: colors.textHint)
              : MusicCoverImage(
                  url: channel.coverUrl,
                  width: 44,
                  height: 44,
                  errorWidget: Icon(Icons.radio, color: colors.textHint),
                ),
        ),
      ),
      title: Text(
        channel.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 14,
          color: playing ? colors.primary : colors.textPrimary,
          fontWeight: playing ? FontWeight.w600 : FontWeight.normal,
        ),
      ),
      subtitle: Text(
        track?.display ?? channel.description,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: colors.textSecondary),
      ),
      trailing: _busy
          ? null
          : Icon(
              playing ? Icons.check_circle : Icons.radio_button_unchecked,
              size: 20,
              color: playing ? colors.primary : colors.textHint,
            ),
      onTap: _busy ? null : () => _select(channel),
    );
  }

  Future<void> _select(DifmChannel channel) async {
    if (_busy) return;
    setState(() => _busy = true);
    final coverOk = await ref
        .read(difmSelectionProvider.notifier)
        .selectChannel(channel);
    final played = await ref
        .read(difmPlaybackControllerProvider.notifier)
        .play(channel);
    if (!mounted) return;
    setState(() => _busy = false);
    final colors = ref.read(themeColorsProvider);
    final messenger = ScaffoldMessenger.of(context);
    final message = context.tr('已保存频道，但无法获取播放地址');

    if (!coverOk) {
      await showDifmCoverFallbackDialog(context, colors);
      if (mounted) Navigator.pop(context);
      return;
    }
    Navigator.pop(context);
    if (!played) {
      final reason = ref.read(difmLastErrorProvider);
      messenger.showSnackBar(
        SnackBar(content: Text(reason == null ? message : '$message：$reason')),
      );
    }
  }
}
