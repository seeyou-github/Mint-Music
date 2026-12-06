/// 插件音源名称与平台 id 之间的归一化映射。
///
/// 澜音（cr）/ 洛雪（lx）插件直接声明 `sourceId`，而 MusicFree 插件只声明一个
/// `platform` 名称（例如「网易128k」「bilibili」）。为了让「搜索源选择器」拿到
/// 的 id 与插件内部声明的 id 完全一致，名称到 id 的推导规则必须同时存在于两侧：
///
/// * Dart：本文件；
/// * JS：`assets/plugin_modules/musicfree_adapter.js` 的 `__mfSourceIdFromName`。
///
/// 两者的匹配顺序与关键字表必须保持同步，否则会出现「界面列出音源，但搜索
/// 传下去的 id 找不到对应宿主」的问题。
class SourceIdMapping {
  const SourceIdMapping._();

  /// 音源 id 的插件分隔符：`平台id@插件id`。
  static const String pluginSeparator = '@';

  /// 拆成 `(平台 id, 插件 id)`；裸平台 id 的插件部分为 null。
  ///
  /// 应用层音源 id 有两种形态：裸平台 id（`wy`，歌曲 / 收藏只记平台）和
  /// 插件变体（`wy@插件id`，界面上选中的具体插件）。所有拆分都走这里，
  /// 避免各处各写一遍 `indexOf('@')` 出现不一致。
  static (String baseId, String? pluginId) split(String sourceId) {
    final trimmed = sourceId.trim();
    final index = trimmed.indexOf(pluginSeparator);
    if (index <= 0 || index >= trimmed.length - 1) return (trimmed, null);
    return (trimmed.substring(0, index), trimmed.substring(index + 1));
  }

  /// 只取平台 id（`wy@插件id` → `wy`）。
  static String baseIdOf(String sourceId) => split(sourceId).$1;

  /// 已知音源 id → 展示名。
  static const Map<String, String> idToName = {
    'wy': '网易云音乐',
    'kg': '酷狗音乐',
    'kw': '酷我音乐',
    'tx': 'QQ音乐',
    'mg': '咪咕音乐',
    'qsvip': '汽水VIP',
  };

  /// 精确名称别名表（键统一小写）。
  static const Map<String, String> aliases = {
    'wy': 'wy',
    '网易': 'wy',
    '网易云': 'wy',
    '网易云音乐': 'wy',
    'netease': 'wy',
    'neteasemusic': 'wy',
    'kg': 'kg',
    '酷狗': 'kg',
    '酷狗音乐': 'kg',
    'kugou': 'kg',
    'kw': 'kw',
    '酷我': 'kw',
    '酷我音乐': 'kw',
    'kuwo': 'kw',
    'tx': 'tx',
    'qq': 'tx',
    'qq音乐': 'tx',
    'qqmusic': 'tx',
    'mg': 'mg',
    '咪咕': 'mg',
    '咪咕音乐': 'mg',
    'migu': 'mg',
    'qsvip': 'qsvip',
    '汽水': 'qsvip',
    '汽水音乐': 'qsvip',
    '汽水vip': 'qsvip',
    // 落雪脚本用 'qs' 表示汽水音乐。
    'qs': 'qsvip',
  };

  /// 关键字（模糊）别名表，顺序敏感：先命中者优先。
  static const List<List<String>> _keywordAliases = [
    ['网易', 'wy'],
    ['netease', 'wy'],
    ['163', 'wy'],
    ['酷狗', 'kg'],
    ['kugou', 'kg'],
    ['酷我', 'kw'],
    ['kuwo', 'kw'],
    ['qq', 'tx'],
    ['咪咕', 'mg'],
    ['migu', 'mg'],
    ['汽水', 'qsvip'],
    ['qsvip', 'qsvip'],
  ];

  /// 名称 → 已知音源 id；无法识别时返回 null。
  ///
  /// [name] 既可能是平台的规范名称（如「网易云音乐」），也可能是插件声明的
  /// platform（如「网易128k」「MiguMusic」）。
  static String? knownId(String name) {
    final lower = name.trim().toLowerCase();
    if (lower.isEmpty) return null;

    final exact = aliases[lower];
    if (exact != null) return exact;

    for (final entry in _keywordAliases) {
      if (lower.contains(entry[0])) return entry[1];
    }
    return null;
  }

  /// 名称 → 最终音源 id。
  ///
  /// 优先级：已知别名 → 名称中的 ASCII 片段 → 原始名称（保证 id 永远可用）。
  /// 与 `musicfree_adapter.js` 中 `__mfSourceIdFromName` 的行为一致。
  static String deriveId(String name) {
    final known = knownId(name);
    if (known != null) return known;

    final trimmed = name.trim();
    final ascii = trimmed.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    if (ascii.isNotEmpty) return ascii;
    return trimmed.isEmpty ? 'src' : trimmed;
  }

  /// 两个平台 id 是否指向同一个音源平台。
  ///
  /// 各插件自己声明 platform 名称，同一个平台可能被写成 `bilibili` 和
  /// `官方_Bilibili_音乐`（归一化后是 `bilibili` 与 `bilibili`…带尾巴）：
  /// 「关注歌手」这类跨设备数据只记平台，落到另一台设备上要能认出这是
  /// 同一个平台才能绑到本机装的插件，所以不能只比字符串是否相等。
  ///
  /// 规则：完全相等 → 已知别名相等（`qq` / `tx`）→ 归一化后相等 → 归一化后
  /// 互为前缀（至少 4 个字符，避免 `wy` / `wyy` 这种短 id 误判）。
  static bool samePlatform(String a, String b) {
    final left = a.trim().toLowerCase();
    final right = b.trim().toLowerCase();
    if (left.isEmpty || right.isEmpty) return false;
    if (left == right) return true;

    final knownLeft = knownId(left);
    final knownRight = knownId(right);
    if (knownLeft != null && knownLeft == knownRight) return true;

    final normLeft = _normalizeId(left);
    final normRight = _normalizeId(right);
    if (normLeft.isEmpty || normRight.isEmpty) return false;
    if (normLeft == normRight) return true;
    if (normLeft.length < 4 || normRight.length < 4) return false;
    return normLeft.startsWith(normRight) || normRight.startsWith(normLeft);
  }

  static String _normalizeId(String value) =>
      value.replaceAll(RegExp(r'[^a-z0-9]'), '');
}
