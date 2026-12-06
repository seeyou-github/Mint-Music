import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../../core/platform/app_paths.dart';

/// DI.FM 的「易变配置」：域名、接口路径、UA、字段名、重试次数。
///
/// 这些值最容易被对方改接口搞失效，所以不写死在代码里。加载优先级：
///
/// 1. 外部覆盖文件 `<AppData>/config/setting/difm.json`
///    （Windows 上就是 `Music.exe` 同级 `AppData\config\setting\difm.json`）——
///    改完重启即可生效，**不需要重新构建**；
/// 2. 构建产物里打包的资产 `assets/config/difm.json`（默认值，随版本发布）；
/// 3. 代码里的 [fallback]。
///
/// 外部文件固定放 `config\setting`：启动时的旧结构迁移会把直接丢在
/// `config\` 下的散落文件统一搬进 `setting\`（见 `AppPaths`），放这里才稳。
/// 为了兼容，`config\difm.json` 也会作为旧位置兜底读取一次。
///
/// 任何一层解析失败都只打日志并继续往下退，保证配置写坏不会把功能整个弄挂。
///
/// UA 例外：DI.FM 会按 UA 决定是否下发签名音频地址，并且 UA 会失效，所以
/// 每次启动都会随机生成一个**短格式** UA（形如
/// `Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36`，不生成完整 Chrome
/// 串），覆盖配置里的 `userAgent`；播放时拿到空曲目也会自动换一个再试。
/// 用户在「UA 设置」里手动改过之后，本次运行就不再随机，直到下次启动。
/// 运行时的 UA 只存内存；`difm.json` 里的初始 UA 可在「UA 设置」第一个
/// 输入框里单独修改，会真正写回文件。
class DifmConfig {
  const DifmConfig({
    required this.homeUrl,
    required this.apiBaseUrl,
    required this.userAgent,
    required this.sessionKeyField,
    required this.audioTokenField,
    required this.sessionCacheMinutes,
    required this.sessionAttempts,
    required this.streamQuality,
    required this.endpoints,
  });

  /// 打包进构建产物的默认配置。
  static const String assetPath = 'assets/config/difm.json';

  /// 外部覆盖文件名（放在 `<AppData>/config/` 下）。
  static const String overrideFileName = 'difm.json';

  /// 代码内置兜底值：资产和外部文件都读不到时用它。
  static const DifmConfig fallback = DifmConfig(
    homeUrl: 'https://www.di.fm/',
    apiBaseUrl: 'https://api.audioaddict.com/v1/di',
    // 必须伪装成浏览器：AudioAddict 只给「像浏览器」的 UA 下发签名音频地址，
    // 自报 MintMusic 的 UA 虽然 routine 仍返回曲目，但每条曲目的 content 都是
    // 空对象（`is_show_asset: false`），解析出来就是 0 首可播放曲目。
    // 注意 UA 必须全流程一致：首页取会话、channels、routines 都用它，否则
    // 会话会因为「与取会话时的 UA 不一致」被判成 403 Invalid Session。
    // 这串不带 Chrome 版本号也实测可用（首页 200、5 首全带签名地址），
    // 而且更不容易随对方校验版本号失效。
    userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
    sessionKeyField: 'session_key',
    audioTokenField: 'audio_token',
    sessionCacheMinutes: 10,
    sessionAttempts: 5,
    streamQuality: 'public3',
    endpoints: {
      'channels': '/channels',
      'categories': '/channel_filters',
      'routine': '/routines/channel/{id}',
      'listen': '/listen/{quality}/{key}',
    },
  );

  final String homeUrl;
  final String apiBaseUrl;
  final String userAgent;

  /// 首页内嵌 JSON 里会话字段的名字。
  final String sessionKeyField;
  final String audioTokenField;

  /// 会话内存缓存时长：有效期内复用，避免每次续播都重新下载首页。
  final int sessionCacheMinutes;

  /// 抓首页的重试次数（Cloudflare 偶尔会返回挑战页）。
  final int sessionAttempts;

  /// 免费档位：`public3` 是 96k MP3，`public1` 是 64k AAC。
  final String streamQuality;

  /// 接口路径模板，可用占位符 `{id}`、`{quality}`、`{key}`。
  final Map<String, String> endpoints;

  Duration get sessionCacheTtl => Duration(minutes: sessionCacheMinutes);

  /// 取接口路径；配置里漏了某项时退回内置默认值。
  String endpoint(String name) =>
      endpoints[name] ?? fallback.endpoints[name] ?? '';

  factory DifmConfig.fromJson(Map<String, dynamic> json) {
    const base = fallback;
    String text(String key, String def) {
      final value = json[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
      return def;
    }

    int number(String key, int def) {
      final value = json[key];
      if (value is num) return value.toInt();
      if (value is String) return int.tryParse(value.trim()) ?? def;
      return def;
    }

    // 端点逐项合并：只覆盖配置里写了的，没写的继续用默认值。
    final endpoints = <String, String>{...base.endpoints};
    final rawEndpoints = json['endpoints'];
    if (rawEndpoints is Map) {
      rawEndpoints.forEach((key, value) {
        if (value is String && value.trim().isNotEmpty) {
          endpoints['$key'] = value.trim();
        }
      });
    }

    return DifmConfig(
      homeUrl: text('homeUrl', base.homeUrl),
      apiBaseUrl: text('apiBaseUrl', base.apiBaseUrl),
      userAgent: text('userAgent', base.userAgent),
      sessionKeyField: text('sessionKeyField', base.sessionKeyField),
      audioTokenField: text('audioTokenField', base.audioTokenField),
      sessionCacheMinutes: number(
        'sessionCacheMinutes',
        base.sessionCacheMinutes,
      ),
      sessionAttempts: number('sessionAttempts', base.sessionAttempts),
      streamQuality: text('streamQuality', base.streamQuality),
      endpoints: endpoints,
    );
  }

  static DifmConfig? _cached;
  static Future<DifmConfig>? _loading;

  /// 本次启动使用的 UA：默认随机生成；用户手动设置后固定为用户值。
  static String? _sessionUserAgent;

  /// 配置文件里读到的初始 UA（随机覆盖前），供「UA 设置」展示与修改。
  static String? _initialUserAgent;

  /// 用户是否在「UA 设置」里手动改过：为 true 时本次运行不再自动随机。
  static bool _userAgentPinned = false;

  /// 已解析的配置（未加载时为 null，供同步读取的地方兜底）。
  static DifmConfig? get cached => _cached;

  /// 配置文件（`difm.json`）里的初始 UA；未加载时为 null。
  static String? get initialUserAgent => _initialUserAgent;

  /// 加载配置（进程内只解析一次）。
  static Future<DifmConfig> load() {
    final loading = _loading;
    if (loading != null) return loading;
    final future = _load();
    _loading = future;
    return future;
  }

  static Future<DifmConfig> _load() async {
    final base = await _readExternal() ?? await _readBundled() ?? fallback;
    _initialUserAgent = base.userAgent;
    // 每次启动换一个随机浏览器 UA：DI.FM 会按 UA 决定是否下发签名音频，
    // 固定 UA 一旦被识别/失效就会一直播不了，随机反而更稳。
    String ua;
    if (_userAgentPinned) {
      ua = _sessionUserAgent ?? base.userAgent;
    } else {
      ua = _sessionUserAgent ??= _randomUserAgent(avoid: base.userAgent);
    }
    final config = base.copyWith(userAgent: ua);
    _cached = config;
    return config;
  }

  /// 播放拿到空曲目时换一个新的随机 UA。
  ///
  /// 返回 false 表示用户本次运行手动设过 UA，不覆盖用户的选择。
  static bool rotateUserAgent() {
    if (_userAgentPinned) return false;
    final next = _randomUserAgent(
      avoid: _sessionUserAgent ?? _cached?.userAgent,
    );
    _sessionUserAgent = next;
    _cached = null;
    _loading = null;
    debugPrint('[DifmConfig] 已切换随机 UA: $next');
    return true;
  }

  /// 生成随机 UA，统一用「短格式」：
  ///
  ///     Mozilla/5.0 (<平台>) AppleWebKit/<引擎版本>[ <可选尾串>]
  ///
  /// DI.FM 只按「像浏览器」判断是否下发签名音频，短串和完整 Chrome 串效果
  /// 一样（已实测：平台 / AppleWebKit 版本 / 尾串的任意组合都能拿到全部
  /// 曲目），所以这里刻意**不生成** `(KHTML, like Gecko) Chrome/x.y.z.w
  /// Safari/537.36` 那种完整格式，避免出现被记录的固定特征。
  static String _randomUserAgent({String? avoid}) {
    const platforms = <String>[
      'Windows NT 10.0; Win64; x64',
      'Windows NT 6.1; Win64; x64',
      'Windows NT 10.0; WOW64',
      'Macintosh; Intel Mac OS X 10_15_7',
      'Macintosh; Intel Mac OS X 11_7_10',
      'X11; Linux x86_64',
      'X11; Ubuntu; Linux x86_64',
      'X11; Fedora; Linux x86_64',
    ];
    const engines = <String>['537.36', '537.35', '605.1.15'];
    // 尾串留空居多，偶尔带一个 Safari / Version / Mobile 片段增加差异。
    const tails = <String>[
      '',
      '',
      '',
      'Safari/537.36',
      'Version/16.6 Safari/605.1.15',
      'Mobile/15E148',
    ];
    for (var attempt = 0; attempt < 8; attempt++) {
      final platform = platforms[_random.nextInt(platforms.length)];
      final engine = engines[_random.nextInt(engines.length)];
      final tail = tails[_random.nextInt(tails.length)];
      final ua =
          'Mozilla/5.0 ($platform) AppleWebKit/$engine'
          '${tail.isEmpty ? '' : ' $tail'}';
      if (ua == avoid) continue;
      if (_isBannedUserAgent(ua)) continue;
      return ua;
    }
    return fallback.userAgent;
  }

  /// 兜底拦截完整 Chrome 格式（`(KHTML, like Gecko) Chrome/x Safari/...`）。
  ///
  /// 正常生成路径不会拼出这种串，这里只是防止以后改模板时又退回去。
  static bool _isBannedUserAgent(String ua) =>
      ua.contains('KHTML, like Gecko') && ua.contains('Chrome/');

  static final math.Random _random = math.Random();

  /// 只改 UA，其它字段保持原样。
  DifmConfig copyWith({String? userAgent}) => DifmConfig(
    homeUrl: homeUrl,
    apiBaseUrl: apiBaseUrl,
    userAgent: userAgent ?? this.userAgent,
    sessionKeyField: sessionKeyField,
    audioTokenField: audioTokenField,
    sessionCacheMinutes: sessionCacheMinutes,
    sessionAttempts: sessionAttempts,
    streamQuality: streamQuality,
    endpoints: endpoints,
  );

  /// 外部配置的候选位置：新位置（`config\setting`）优先，旧的 `config\` 兜底。
  static Future<List<File>> _overrideCandidates() async {
    final setting = await AppPaths.settingsDirectory();
    final root = await AppPaths.rootDirectory();
    return [
      File(p.join(setting.path, overrideFileName)),
      File(p.join(root.path, AppPaths.configFolderName, overrideFileName)),
    ];
  }

  /// 外部覆盖文件：`<AppData>/config/setting/difm.json`。
  ///
  /// 旧版本放在 `config\` 根下；启动迁移会把这类散落文件搬进 `setting\`，
  /// 所以这里先读 setting，再按旧位置兜底读一次。
  static Future<DifmConfig?> _readExternal() async {
    try {
      for (final file in await _overrideCandidates()) {
        if (!await file.exists()) continue;
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map) continue;
        debugPrint('[DifmConfig] 使用外部配置: ${file.path}');
        return DifmConfig.fromJson(Map<String, dynamic>.from(decoded));
      }
      return null;
    } catch (error) {
      debugPrint('[DifmConfig] 外部配置读取失败，改用内置配置: $error');
      return null;
    }
  }

  /// 设置本次运行实际使用的 UA（只存内存）。
  ///
  /// 不写 `config\setting\difm.json`：运行时的随机 / 手动 UA 退出应用就作废，
  /// 配置文件里始终保留初始 UA。设置后本次运行不再自动随机，直到下次启动。
  ///
  /// 清空进程内配置缓存后，调用方还需重建 `DifmApi`（旧实例缓存着旧 UA
  /// 与绑定旧 UA 的会话）。
  static void setSessionUserAgent(String userAgent) {
    final value = userAgent.trim();
    if (value.isEmpty) return;
    _sessionUserAgent = value;
    _userAgentPinned = true;
    _cached = null;
    _loading = null;
    debugPrint('[DifmConfig] 已设置本次运行 UA（仅内存）: $value');
  }

  /// 把初始 UA 真正写回 `config\setting\difm.json`（「UA 设置」第一个输入框）。
  ///
  /// 以已有外部配置为底（没有就用打包资产），其它字段原样保留；只改下次
  /// 启动时的初始值，不影响本次运行正在使用的 UA。写盘后清空配置缓存，
  /// 下次 [load] 重新读盘。
  static Future<void> saveInitialUserAgent(String userAgent) async {
    final value = userAgent.trim();
    if (value.isEmpty) return;
    final data = <String, dynamic>{...?await _rawOverrideOrAsset()};
    data['userAgent'] = value;
    final file = (await _overrideCandidates()).first;
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    await file.writeAsString(const JsonEncoder.withIndent('  ').convert(data));
    _initialUserAgent = value;
    _cached = null;
    _loading = null;
    debugPrint('[DifmConfig] 已写入初始 UA: ${file.path}');
  }

  /// 现有外部配置的原始 JSON；没有外部文件就退回打包资产，保证写回不丢字段。
  static Future<Map<String, dynamic>?> _rawOverrideOrAsset() async {
    for (final file in await _overrideCandidates()) {
      try {
        if (!await file.exists()) continue;
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (error) {
        debugPrint('[DifmConfig] 读取外部配置失败: $error');
      }
    }
    try {
      final decoded = jsonDecode(await rootBundle.loadString(assetPath));
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (error) {
      debugPrint('[DifmConfig] 读取内置配置失败: $error');
    }
    return null;
  }

  /// 构建产物里打包的默认配置。
  static Future<DifmConfig?> _readBundled() async {
    try {
      final decoded = jsonDecode(await rootBundle.loadString(assetPath));
      if (decoded is! Map) return null;
      return DifmConfig.fromJson(Map<String, dynamic>.from(decoded));
    } catch (error) {
      debugPrint('[DifmConfig] 内置配置读取失败，使用代码默认值: $error');
      return null;
    }
  }
}
