import 'package:flutter/material.dart';

import '../../../core/l10n/l10n.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../data/difm_config.dart';

/// DI.FM 的 User-Agent 设置弹窗。
///
/// 只负责输入：返回用户确认的 UA（取消或内容为空返回 null），落盘由调用方
/// 交给 [DifmConfig.saveUserAgent]。
Future<String?> showDifmUaDialog(BuildContext context, ThemeColors colors) {
  final controller = TextEditingController(
    text: DifmConfig.cached?.userAgent ?? DifmConfig.fallback.userAgent,
  );
  return showDialog<String>(
    context: context,
    builder: (ctx) {
      return AlertDialog(
        backgroundColor: colors.dialogSurface,
        title: Text(
          ctx.tr('DI.FM 的 User-Agent'),
          style: TextStyle(fontSize: 16, color: colors.textPrimary),
        ),
        content: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                ctx.tr(
                  'UA 每次启动自动随机（浏览器 UA）；播放时接口返回空曲目也会自动换一个再试。这里手动设置的 UA 只在本次运行生效，下次启动会重新随机。',
                ),
                style: TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  color: colors.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              TextField(
                controller: controller,
                autofocus: true,
                minLines: 1,
                maxLines: 3,
                style: TextStyle(fontSize: 13, color: colors.textPrimary),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: colors.dialogSurfaceVariant,
                  hintText: DifmConfig.fallback.userAgent,
                  hintStyle: TextStyle(fontSize: 13, color: colors.textHint),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                ctx.tr(
                  '保存到 AppData\\config\\setting\\difm.json，立即生效；本次运行不再自动随机。',
                ),
                style: TextStyle(fontSize: 11, color: colors.textHint),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => controller.text = DifmConfig.fallback.userAgent,
            child: Text(
              ctx.tr('恢复默认'),
              style: TextStyle(color: colors.primary),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('取消'), style: TextStyle(color: colors.textHint)),
          ),
          TextButton(
            onPressed: () {
              final value = controller.text.trim();
              Navigator.pop(ctx, value.isEmpty ? null : value);
            },
            child: Text(ctx.tr('保存'), style: TextStyle(color: colors.primary)),
          ),
        ],
      );
    },
  ).whenComplete(controller.dispose);
}
