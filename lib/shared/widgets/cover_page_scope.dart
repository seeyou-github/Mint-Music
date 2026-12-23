import 'package:flutter/widgets.dart';

import '../services/cover_image_key.dart';

/// 封面缓存页面作用域：由列表页在 build 外层包一层，把「当前是哪一页」下发给
/// 下面所有封面组件（`MusicCoverImage` / `_SongCover`）。
///
/// [owner] 页面标识：`discover.playlists` / `search.songs` / `search.playlists`
/// / `search.albums` / `search.artists` / `playlist.<id>` …
/// [page] 该视图的数据分页索引；不分页的整屏列表固定为 0。
/// [paginated] 分页视图为 true：窗口内的整页解码像素常驻（滚出视口也不释放）。
class CoverPageScope extends InheritedWidget {
  const CoverPageScope({
    super.key,
    required this.owner,
    required this.page,
    this.paginated = true,
    required super.child,
  });

  final String owner;
  final int page;
  final bool paginated;

  CoverScopeInfo get info =>
      CoverScopeInfo(owner: owner, page: page, paginated: paginated);

  static CoverPageScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CoverPageScope>();

  /// 供不需要重建依赖的场景（取图回调）读取。
  static CoverScopeInfo? infoOf(BuildContext context) =>
      maybeOf(context)?.info;

  @override
  bool updateShouldNotify(CoverPageScope oldWidget) =>
      owner != oldWidget.owner ||
      page != oldWidget.page ||
      paginated != oldWidget.paginated;
}

/// 解码边长 = 卡片宽 × dpr，夹在 [minSide, 300]。
///
/// 5 列桌面卡片（~316 逻辑像素）在 dpr=1 下取 300；44px 歌曲列表封面按 dpr
/// 取 64 / 88 / 132。
int coverDecodeSideFor(
  double cardWidth,
  double devicePixelRatio, {
  int minSide = 64,
  int maxSide = 300,
}) {
  final dpr =
      devicePixelRatio.isFinite && devicePixelRatio > 0 ? devicePixelRatio : 1.0;
  if (!cardWidth.isFinite || cardWidth <= 0) return maxSide;
  return (cardWidth * dpr).ceil().clamp(minSide, maxSide);
}

int coverDecodeSide(
  BuildContext context,
  double cardWidth, {
  int minSide = 64,
  int maxSide = 300,
}) {
  final dpr = MediaQuery.maybeOf(context)?.devicePixelRatio ?? 1.0;
  return coverDecodeSideFor(cardWidth, dpr, minSide: minSide, maxSide: maxSide);
}