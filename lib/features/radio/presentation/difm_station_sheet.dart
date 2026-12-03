import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/l10n/l10n.dart';
import '../../../core/theme/app_surface.dart';
import '../../../core/theme/theme_provider.dart';
import '../../../shared/widgets/music_cover_image.dart';
import '../application/difm_providers.dart';

/// DI.FM 频道选择弹层：搜索频道 + 显示当前曲目 + 点按直接播放。
///
/// 入口放在电台面板里；这里只负责选频道，播放复用 App 的主播放器。
Future<void> showDifmStationSheet(BuildContext context, ThemeColors colors) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: colors.dialogSurface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => const DifmStationSheet(),
  );
}

class DifmStationSheet extends ConsumerStatefulWidget {
  const DifmStationSheet({super.key});

  @override
  ConsumerState<DifmStationSheet> createState() => _DifmStationSheetState();
}

class _DifmStationSheetState extends ConsumerState<DifmStationSheet> {
  final _searchController = TextEditingController();
  String _query = '';
  bool _playing = false;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    final channels = ref.watch(difmChannelsProvider);
    final tracks = ref.watch(difmNowPlayingProvider).valueOrNull ?? const {};
    final currentKey = ref.watch(currentDifmChannelProvider);
    final height = MediaQuery.sizeOf(context).height * 0.82;

    return SizedBox(
      height: height,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
            child: Row(
              children: [
                Icon(Icons.radio, size: 20, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.tr('DI.FM 网络电台'),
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
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
            child: TextField(
              controller: _searchController,
              onChanged: (value) => setState(() => _query = value.trim()),
              style: TextStyle(fontSize: 14, color: colors.textPrimary),
              decoration: InputDecoration(
                hintText: context.tr('搜索频道名称'),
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
          const SizedBox(height: 4),
          Expanded(
            child: channels.when(
              data: (list) {
                final query = _query.toLowerCase();
                final visible = query.isEmpty
                    ? list
                    : list
                          .where(
                            (c) =>
                                c.name.toLowerCase().contains(query) ||
                                c.key.toLowerCase().contains(query),
                          )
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
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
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
      trailing: _playing
          ? SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: colors.primary,
              ),
            )
          : Icon(
              playing ? Icons.equalizer : Icons.play_arrow,
              size: 20,
              color: playing ? colors.primary : colors.textHint,
            ),
      onTap: _playing ? null : () => _play(channel),
    );
  }

  Future<void> _play(DifmChannel channel) async {
    if (_playing) return;
    setState(() => _playing = true);
    try {
      final ok = await ref.read(difmPlaybackControllerProvider).play(channel);
      if (!mounted) return;
      if (!ok) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(context.tr('无法获取该频道的播放地址'))));
        return;
      }
      Navigator.pop(context);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.tr('播放失败：$error'))));
    } finally {
      if (mounted) setState(() => _playing = false);
    }
  }
}
