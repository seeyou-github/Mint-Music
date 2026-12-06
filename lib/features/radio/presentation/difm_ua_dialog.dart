import 'package:flutter/material.dart';

import '../../../core/l10n/l10n.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../data/difm_config.dart';

/// 「UA 设置」弹窗的编辑结果。
class DifmUaEdit {
  const DifmUaEdit({
    required this.initialUserAgent,
    required this.sessionUserAgent,
  });

  /// 第一个输入框：`difm.json` 里的初始 UA（保存时真正写盘）。
  final String initialUserAgent;

  /// 第二个输入框：本次运行实际使用的 UA（只存内存）。
  final String sessionUserAgent;
}

/// DI.FM 的 User-Agent 设置弹窗。
///
/// 两个输入框：初始 UA 写回 `difm.json`，当前 UA 只改内存（见
/// [DifmConfig.saveInitialUserAgent] / [DifmConfig.setSessionUserAgent]）。
/// 取消返回 null。
Future<DifmUaEdit?> showDifmUaDialog(BuildContext context, ThemeColors colors) {
  final initialController = TextEditingController(
    text: DifmConfig.initialUserAgent ?? DifmConfig.fallback.userAgent,
  );
  final sessionController = TextEditingController(
    text: DifmConfig.cached?.userAgent ?? DifmConfig.fallback.userAgent,
  );
  return showDialog<DifmUaEdit>(
    context: context,
    builder: (ctx) {
      return AlertDialog(
        backgroundColor: colors.dialogSurface,
        title: Text(
          ctx.tr('DI.FM 的 User-Agent'),
          style: TextStyle(fontSize: 16, color: colors.textPrimary),
        ),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ctx.tr(
                    '初始 UA 是 difm.json 里的基础值（每次启动会被随机值覆盖）；当前 UA 是本次运行真正发出去的 UA。两个都能改。',
                  ),
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.5,
                    color: colors.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                _UaField(
                  controller: initialController,
                  colors: colors,
                  label: ctx.tr('初始 UA（difm.json）'),
                  resetLabel: ctx.tr('恢复默认'),
                  hint: ctx.tr(
                    '保存后真正写入 AppData\\config\\setting\\difm.json，下次启动生效。',
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                _UaField(
                  controller: sessionController,
                  colors: colors,
                  label: ctx.tr('当前 UA（本次运行）'),
                  resetLabel: ctx.tr('恢复默认'),
                  hint: ctx.tr('只保存在内存，退出应用即清除，difm.json 不会被修改；保存后本次运行不再自动随机。'),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('取消'), style: TextStyle(color: colors.textHint)),
          ),
          TextButton(
            onPressed: () {
              final initial = initialController.text.trim();
              final session = sessionController.text.trim();
              Navigator.pop(
                ctx,
                DifmUaEdit(
                  initialUserAgent: initial.isEmpty
                      ? (DifmConfig.initialUserAgent ?? '')
                      : initial,
                  sessionUserAgent: session.isEmpty
                      ? (DifmConfig.cached?.userAgent ?? '')
                      : session,
                ),
              );
            },
            child: Text(ctx.tr('保存'), style: TextStyle(color: colors.primary)),
          ),
        ],
      );
    },
  ).whenComplete(() {
    initialController.dispose();
    sessionController.dispose();
  });
}

/// 一组「标题 + 恢复默认 + 输入框 + 说明」。
class _UaField extends StatelessWidget {
  const _UaField({
    required this.controller,
    required this.colors,
    required this.label,
    required this.resetLabel,
    required this.hint,
  });

  final TextEditingController controller;
  final ThemeColors colors;
  final String label;
  final String resetLabel;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: colors.textPrimary,
                ),
              ),
            ),
            TextButton(
              onPressed: () => controller.text = DifmConfig.fallback.userAgent,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 28),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                resetLabel,
                style: TextStyle(fontSize: 12, color: colors.primary),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        TextField(
          controller: controller,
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
        const SizedBox(height: 6),
        Text(hint, style: TextStyle(fontSize: 11, color: colors.textHint)),
      ],
    );
  }
}
