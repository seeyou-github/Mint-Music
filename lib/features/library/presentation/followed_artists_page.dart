import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/app_page_background.dart';
import '../../../core/constants/app_routes.dart';
import '../../../core/l10n/l10n.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../../../core/utils/responsive_layout.dart';
import '../../../shared/widgets/music_cover_image.dart';
import '../../../shared/widgets/source_name_tag.dart';
import '../../discover/domain/models/search_collection.dart';
import '../../plugin/application/plugin_providers.dart';
import '../application/followed_artist_providers.dart';
import '../domain/models/followed_artist.dart';

/// 收藏页里的「关注歌手」详情页。
///
/// 顶部是固定封面 + 标题 + 关注数量，不放播放 / 收藏等操作按钮；
/// 列表项只展示头像、名称、歌曲 / 专辑数量与所在音源，点进去打开歌手主页。
class FollowedArtistsPage extends ConsumerWidget {
  const FollowedArtistsPage({super.key});

  static const String coverAsset = 'assets/images/followed_artists.png';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = ref.watch(themeColorsProvider);
    final artistsAsync = ref.watch(followedArtistsProvider);

    return AppPageBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              _buildHeader(
                context,
                ref,
                colors,
                artistsAsync.valueOrNull?.length ?? 0,
              ),
              Expanded(
                child: artistsAsync.when(
                  data: (artists) => artists.isEmpty
                      ? _buildEmpty(context, colors)
                      : ListView.builder(
                          padding: EdgeInsets.fromLTRB(
                            ResponsiveLayout.horizontalPadding(context),
                            AppSpacing.sm,
                            ResponsiveLayout.horizontalPadding(context),
                            AppSpacing.miniPlayerHeight + AppSpacing.lg,
                          ),
                          itemCount: artists.length,
                          itemBuilder: (context, index) => _buildArtistTile(
                            context,
                            colors,
                            ref,
                            artists[index],
                          ),
                        ),
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (e, _) => Center(
                    child: Text(
                      context.tr('加载失败'),
                      style: TextStyle(color: colors.textHint),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context,
    WidgetRef ref,
    ThemeColors colors,
    int count,
  ) {
    return Container(
      padding: EdgeInsets.fromLTRB(
        AppSpacing.md + AppSpacing.sm,
        MediaQuery.paddingOf(context).top + AppSpacing.md + AppSpacing.sm,
        AppSpacing.md + AppSpacing.lg,
        AppSpacing.sm + AppSpacing.sm,
      ),
      color: ref.watch(detailPageHeaderSurfaceProvider),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Android 靠系统返回手势 / 返回键；其它平台保留一个纯导航返回箭头，
          // 顶部不放任何操作按钮。
          if (!Platform.isAndroid) ...[
            GestureDetector(
              onTap: () => context.pop(),
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xs),
                child: Icon(
                  Icons.arrow_back,
                  size: 24,
                  color: colors.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
          ],
          ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.md),
            child: Image.asset(
              coverAsset,
              width: 120,
              height: 120,
              fit: BoxFit.cover,
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  context.tr('关注的歌手'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: colors.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  context.tr('已关注 $count 位歌手'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: colors.textHint),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty(BuildContext context, ThemeColors colors) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Image.asset(coverAsset, width: 72, height: 72, fit: BoxFit.cover),
          const SizedBox(height: AppSpacing.md),
          Text(
            context.tr('还没有关注的歌手'),
            style: TextStyle(fontSize: 15, color: colors.textSecondary),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            context.tr('在歌手主页点「关注」即可添加'),
            style: TextStyle(fontSize: 12, color: colors.textHint),
          ),
        ],
      ),
    );
  }

  Widget _buildArtistTile(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
    FollowedArtist artist,
  ) {
    final sourceName = ref
        .read(musicSourceManagerProvider)
        .sourceDisplayName(artist.source);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Material(
        color: colors.surface,
        borderRadius: BorderRadius.circular(AppRadius.md),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _openArtist(context, artist),
          // 长按取消关注，列表项本身不放「更多」按钮。
          onLongPress: () => _confirmUnfollow(context, ref, artist),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            child: Row(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: artist.coverUrl.isNotEmpty
                        ? MusicCoverImage(
                            url: artist.coverUrl,
                            width: 48,
                            height: 48,
                            fit: BoxFit.cover,
                            errorWidget: _placeholder(colors),
                          )
                        : _placeholder(colors),
                  ),
                ),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        artist.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: colors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${_countText(context, artist.songCount, '首歌曲')} · '
                        '${_countText(context, artist.albumCount, '张专辑')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                SourceNameTag(
                  label: sourceName.isEmpty ? artist.source : sourceName,
                  colors: colors,
                  fontSize: 10,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 数量未知（含旧版本失败时存下的 0）显示「无法获取」，不再显示 0。
  String _countText(BuildContext context, int? count, String unit) {
    if (count == null || count <= 0) return context.tr('无法获取');
    return context.tr('$count $unit');
  }

  Widget _placeholder(ThemeColors colors) => Container(
    color: colors.surfaceVariant,
    alignment: Alignment.center,
    child: Image.asset(coverAsset, width: 48, height: 48, fit: BoxFit.cover),
  );

  void _openArtist(BuildContext context, FollowedArtist artist) {
    final collection = SearchCollection(
      id: artist.artistId,
      title: artist.name,
      type: CollectionType.artist,
      source: artist.source,
      coverUrl: artist.coverUrl.isEmpty ? null : artist.coverUrl,
      worksNum: artist.songCount ?? 0,
      raw: artist.raw,
    );
    context.push(AppRoutes.collectionDetail, extra: collection);
  }

  Future<void> _confirmUnfollow(
    BuildContext context,
    WidgetRef ref,
    FollowedArtist artist,
  ) async {
    final colors = ref.read(themeColorsProvider);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.dialogSurface,
        title: Text(
          context.tr('取消关注'),
          style: TextStyle(color: colors.textPrimary),
        ),
        content: Text(
          context.tr('不再关注「${artist.name}」？'),
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(
              context.tr('取消'),
              style: TextStyle(color: colors.textHint),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(
              context.tr('确定'),
              style: TextStyle(color: colors.error),
            ),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(followedArtistsProvider.notifier).unfollow(artist.id);
    }
  }
}
