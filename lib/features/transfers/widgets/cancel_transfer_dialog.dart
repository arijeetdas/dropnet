import 'package:material_ui/material_ui.dart';

/// Confirmation dialog shown when cancelling an active transfer session.
///
/// Uses fixed-size action buttons ([buttonSize]) so both buttons maintain
/// balanced, consistent proportions across mobile and desktop viewports.
class CancelTransferDialog extends StatelessWidget {
  const CancelTransferDialog({
    super.key,
    required this.isParallel,
    required this.deviceCount,
    required this.onKeepGoing,
    required this.onCancelSession,
  });

  static const Size buttonSize = Size(148, 48);

  final bool isParallel;
  final int deviceCount;
  final VoidCallback onKeepGoing;
  final VoidCallback onCancelSession;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final buttonTextStyle = theme.textTheme.labelLarge?.copyWith(
      fontWeight: FontWeight.w700,
      fontSize: 14,
    );

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Material(
          color: colorScheme.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
            side: BorderSide(
              color: colorScheme.outlineVariant.withValues(alpha: 0.55),
            ),
          ),
          elevation: 8,
          shadowColor: Colors.black.withValues(alpha: 0.22),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 26, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    color: colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(
                    Icons.warning_amber_rounded,
                    color: colorScheme.onErrorContainer,
                    size: 28,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Cancel Transfer?',
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.3,
                    color: colorScheme.onSurface,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 10),
                Text(
                  isParallel
                      ? 'Stop active transfers across all $deviceCount devices? Partially received files will be discarded.'
                      : 'Stop the active transfer session? Partially received files will be discarded.',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    height: 1.45,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      OutlinedButton(
                        onPressed: onKeepGoing,
                        style: OutlinedButton.styleFrom(
                          fixedSize: buttonSize,
                          padding: EdgeInsets.zero,
                          foregroundColor: colorScheme.onSurface,
                          side: BorderSide(
                            color: colorScheme.outlineVariant.withValues(
                              alpha: 0.75,
                            ),
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                          textStyle: buttonTextStyle,
                        ),
                        child: const Text(
                          'Keep Going',
                          maxLines: 1,
                          softWrap: false,
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton(
                        onPressed: onCancelSession,
                        style: FilledButton.styleFrom(
                          fixedSize: buttonSize,
                          padding: EdgeInsets.zero,
                          backgroundColor: colorScheme.error,
                          foregroundColor: colorScheme.onError,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                          textStyle: buttonTextStyle,
                        ),
                        child: const Text(
                          'Cancel Session',
                          maxLines: 1,
                          softWrap: false,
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
    );
  }
}
