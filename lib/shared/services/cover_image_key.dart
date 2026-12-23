import 'package:flutter/foundation.dart';

/// 一张已解码封面在缓存里的身份：图片地址 + 解码边长。
///
/// 与 `ImageProvider` 的 key 保持一致（以 URL 为准，而不是字节对象的身份），
/// 这样同一张封面即使换了字节来源（重新下载、重新生成）也不会在多处各缓存一份。
@immutable
class CoverImageKey {
  const CoverImageKey(this.url, this.decodeSide);

  final String url;
  final int decodeSide;

  @override
  bool operator ==(Object other) =>
      other is CoverImageKey && other.url == url && other.decodeSide == decodeSide;

  @override
  int get hashCode => Object.hash(url, decodeSide);

  @override
  String toString() => 'CoverImageKey($url, $decodeSide)';
}

/// 封面所属的页面作用域（页面标识 + 数据分页索引 + 是否分页视图）。
@immutable
class CoverScopeInfo {
  const CoverScopeInfo({
    required this.owner,
    required this.page,
    this.paginated = true,
  });

  final String owner;
  final int page;

  /// 分页视图为 true：窗口内的整页解码像素常驻（滚出视口也不释放）。
  final bool paginated;

  String get id => '$owner#$page';

  @override
  bool operator ==(Object other) =>
      other is CoverScopeInfo &&
      other.owner == owner &&
      other.page == page &&
      other.paginated == paginated;

  @override
  int get hashCode => Object.hash(owner, page, paginated);

  @override
  String toString() => 'CoverScopeInfo($owner, page: $page, paginated: $paginated)';
}