import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/l10n/l10n.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../data/difm_api.dart';

/// DI.FM 起播失败弹框：请求 / 接口返回 / 错误原因三栏，内容可选中复制。
Future<void> showDifmErrorDialog(
  BuildContext context,
  ThemeColors colors,
  DifmFailure failure,
) {
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final size = MediaQuery.sizeOf(ctx);
      final copyText = [
        '【${ctx.tr('详情请求数据')}】',
        failure.request,
        '',
        '【${ctx.tr('接口返回数据')}】',
        failure.response,
        '',
        '【${ctx.tr('错误原因')}】',
        failure.reason,
        '',
        '【${ctx.tr('提示')}】',
        _uaHintText(ctx),
      ].join('\n');
      return AlertDialog(
        backgroundColor: colors.dialogSurface,
        title: Text(
          ctx.tr('DI.FM 播放失败'),
          style: TextStyle(fontSize: 16, color: colors.textPrimary),
        ),
        content: SizedBox(
          width: math.min(640, size.width * 0.9),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: size.height * 0.65),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _DebugSection(
                    title: ctx.tr('详情请求数据'),
                    body: failure.request,
                    colors: colors,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  _DebugSection(
                    title: ctx.tr('接口返回数据'),
                    body: failure.response,
                    colors: colors,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  _DebugSection(
                    title: ctx.tr('错误原因'),
                    body: failure.reason,
                    colors: colors,
                  ),
                  const SizedBox(height: AppSpacing.md),
                  // 大多数起播失败是 DI.FM 不再给当前 UA 下发音频地址，
                  // 弹框里直接告诉用户去哪里改，省得只看到一串原始 JSON。
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(AppSpacing.sm),
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(AppRadius.md),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.info_outline,
                          size: 16,
                          color: colors.primary,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _uaHintText(ctx),
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.45,
                              color: colors.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: copyText));
              if (!ctx.mounted) return;
              ScaffoldMessenger.of(
                ctx,
              ).showSnackBar(SnackBar(content: Text(ctx.tr('已复制错误详情'))));
            },
            child: Text(
              ctx.tr('复制全部'),
              style: TextStyle(color: colors.primary),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('关闭'), style: TextStyle(color: colors.textHint)),
          ),
        ],
      );
    },
  );
}

/// 起播失败的通用提示：DI.FM 需要浏览器 UA 才会下发音频地址。
String _uaHintText(BuildContext context) => context.tr(
  '提示：DI.FM 只给浏览器 UA 下发音频地址。播放遇到空曲目时应用会自动换随机 UA 重试；若仍失败，请在电台页 DI.FM 卡片右上角「更多 - UA 设置」里手动设置 UA（手动设置后本次运行不再自动随机）。',
);

class _DebugSection extends StatelessWidget {
  const _DebugSection({
    required this.title,
    required this.body,
    required this.colors,
  });

  final String title;
  final String body;
  final ThemeColors colors;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 3,
              height: 14,
              decoration: BoxDecoration(
                color: colors.primary,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 6),
            Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: colors.textPrimary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(AppSpacing.sm),
          decoration: BoxDecoration(
            color: colors.dialogSurfaceVariant,
            borderRadius: BorderRadius.circular(6),
          ),
          child: SelectableText(
            body.trim().isEmpty ? context.tr('（无）') : body,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.45,
              fontFamily: 'Consolas',
              color: colors.textSecondary,
            ),
          ),
        ),
      ],
    );
  }
}
