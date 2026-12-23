import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Semantic tone for [DropNetToast], adapting cleanly to the active Material 3
/// / Monet [ColorScheme].
enum DropNetToastTone { info, success, warning, error }

/// Global floating toast presenter for DropNet.
///
/// Renders a floating, Material 3 Expressive capsule that automatically adapts
/// to the app's active Monet / dynamic [ColorScheme] instead of Flutter's
/// default bottom-anchored white/dark `SnackBar`.
class DropNetToast {
  DropNetToast._();

  static OverlayEntry? _activeEntry;
  static _DropNetToastOverlayState? _activeState;
  static Timer? _dismissTimer;

  /// Shows a floating toast message adapting to the active [ColorScheme].
  static void show(
    BuildContext context,
    String message, {
    DropNetToastTone tone = DropNetToastTone.info,
    Duration duration = const Duration(seconds: 3),
    IconData? icon,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return;

    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) {
      return;
    }

    dismiss(immediate: true);

    final theme = Theme.of(context);
    final entry = OverlayEntry(
      builder: (overlayContext) => _DropNetToastOverlay(
        message: trimmed,
        tone: tone,
        theme: theme,
        icon: icon,
        actionLabel: actionLabel,
        onAction: onAction,
        onMountedState: (state) => _activeState = state,
        onDismissed: () => dismiss(immediate: true),
      ),
    );

    _activeEntry = entry;
    overlay.insert(entry);
    _dismissTimer = Timer(duration, () => dismiss());
  }

  static void info(
    BuildContext context,
    String message, {
    Duration duration = const Duration(seconds: 3),
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    show(
      context,
      message,
      tone: DropNetToastTone.info,
      duration: duration,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  static void success(
    BuildContext context,
    String message, {
    Duration duration = const Duration(seconds: 3),
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    show(
      context,
      message,
      tone: DropNetToastTone.success,
      duration: duration,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  static void warning(
    BuildContext context,
    String message, {
    Duration duration = const Duration(seconds: 3),
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    show(
      context,
      message,
      tone: DropNetToastTone.warning,
      duration: duration,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  static void error(
    BuildContext context,
    String message, {
    Duration duration = const Duration(seconds: 4),
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    show(
      context,
      message,
      tone: DropNetToastTone.error,
      duration: duration,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  /// Dismisses any currently visible toast.
  static void dismiss({bool immediate = false}) {
    _dismissTimer?.cancel();
    _dismissTimer = null;

    if (immediate || _activeState == null) {
      _activeEntry?.remove();
      _activeEntry = null;
      _activeState = null;
      return;
    }

    final entry = _activeEntry;
    final state = _activeState;
    _activeEntry = null;
    _activeState = null;
    state?.animateOut().whenComplete(() {
      try {
        entry?.remove();
      } catch (_) {}
    });
  }

  /// Fallback `SnackBarThemeData` matching DropNet's floating Monet toast style
  /// so even any third-party or legacy `SnackBar` adopts the same look.
  static SnackBarThemeData snackBarTheme(ColorScheme colorScheme) {
    return SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: Color.alphaBlend(
        colorScheme.primaryContainer.withValues(alpha: 0.92),
        colorScheme.surfaceContainerHigh,
      ),
      contentTextStyle: TextStyle(
        color: colorScheme.onPrimaryContainer,
        fontWeight: FontWeight.w600,
        fontSize: 13.5,
      ),
      actionTextColor: colorScheme.primary,
      elevation: 8,
      insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(
          color: colorScheme.primary.withValues(alpha: 0.28),
        ),
      ),
    );
  }
}

class _DropNetToastOverlay extends StatefulWidget {
  const _DropNetToastOverlay({
    required this.message,
    required this.tone,
    required this.theme,
    required this.onMountedState,
    required this.onDismissed,
    this.icon,
    this.actionLabel,
    this.onAction,
  });

  final String message;
  final DropNetToastTone tone;
  final ThemeData theme;
  final IconData? icon;
  final String? actionLabel;
  final VoidCallback? onAction;
  final void Function(_DropNetToastOverlayState state) onMountedState;
  final VoidCallback onDismissed;

  @override
  State<_DropNetToastOverlay> createState() => _DropNetToastOverlayState();
}

class _DropNetToastOverlayState extends State<_DropNetToastOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
    reverseDuration: const Duration(milliseconds: 200),
  );

  late final Animation<double> _opacity = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  late final Animation<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.35),
    end: Offset.zero,
  ).animate(
    CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOutBack,
      reverseCurve: Curves.easeInCubic,
    ),
  );

  late final Animation<double> _scale = Tween<double>(
    begin: 0.94,
    end: 1.0,
  ).animate(
    CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    ),
  );

  @override
  void initState() {
    super.initState();
    widget.onMountedState(this);
    _controller.forward();
  }

  Future<void> animateOut() async {
    if (!mounted) return;
    try {
      await _controller.reverse();
    } catch (_) {}
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  ({
    Color container,
    Color onContainer,
    Color badgeBg,
    Color badgeFg,
    Color border,
    IconData defaultIcon,
  }) _resolvePalette(ColorScheme scheme) {
    return switch (widget.tone) {
      DropNetToastTone.success => (
        container: Color.alphaBlend(
          scheme.primaryContainer.withValues(alpha: 0.90),
          scheme.surfaceContainerHigh,
        ),
        onContainer: scheme.onPrimaryContainer,
        badgeBg: scheme.primary,
        badgeFg: scheme.onPrimary,
        border: scheme.primary.withValues(alpha: 0.32),
        defaultIcon: Icons.check_rounded,
      ),
      DropNetToastTone.warning => (
        container: Color.alphaBlend(
          scheme.tertiaryContainer.withValues(alpha: 0.92),
          scheme.surfaceContainerHigh,
        ),
        onContainer: scheme.onTertiaryContainer,
        badgeBg: scheme.tertiary,
        badgeFg: scheme.onTertiary,
        border: scheme.tertiary.withValues(alpha: 0.35),
        defaultIcon: Icons.warning_amber_rounded,
      ),
      DropNetToastTone.error => (
        container: Color.alphaBlend(
          scheme.errorContainer.withValues(alpha: 0.94),
          scheme.surfaceContainerHigh,
        ),
        onContainer: scheme.onErrorContainer,
        badgeBg: scheme.error,
        badgeFg: scheme.onError,
        border: scheme.error.withValues(alpha: 0.38),
        defaultIcon: Icons.error_outline_rounded,
      ),
      DropNetToastTone.info => (
        container: Color.alphaBlend(
          scheme.secondaryContainer.withValues(alpha: 0.88),
          scheme.surfaceContainerHigh,
        ),
        onContainer: scheme.onSecondaryContainer,
        badgeBg: scheme.primary,
        badgeFg: scheme.onPrimary,
        border: scheme.primary.withValues(alpha: 0.26),
        defaultIcon: Icons.notifications_none_rounded,
      ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final scheme = widget.theme.colorScheme;
    final palette = _resolvePalette(scheme);
    final media = MediaQuery.of(context);
    final bottomInset = media.viewInsets.bottom > 0
        ? media.viewInsets.bottom + 14
        : media.padding.bottom + 24;

    return Positioned(
      left: 16,
      right: 16,
      bottom: bottomInset,
      child: IgnorePointer(
        ignoring: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: FadeTransition(
              opacity: _opacity,
              child: SlideTransition(
                position: _slide,
                child: ScaleTransition(
                  scale: _scale,
                  child: Dismissible(
                    key: ValueKey<String>(
                      '${widget.message}_${widget.tone.name}',
                    ),
                    direction: DismissDirection.down,
                    onDismissed: (_) => widget.onDismissed(),
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        onTap: () => DropNetToast.dismiss(),
                        borderRadius: BorderRadius.circular(24),
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(12, 11, 16, 11),
                          decoration: BoxDecoration(
                            color: palette.container,
                            borderRadius: BorderRadius.circular(24),
                            border: Border.all(
                              color: palette.border,
                              width: 1.1,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: scheme.shadow.withValues(
                                  alpha:
                                      widget.theme.brightness == Brightness.dark
                                          ? 0.42
                                          : 0.16,
                                ),
                                blurRadius: 22,
                                offset: const Offset(0, 8),
                                spreadRadius: -2,
                              ),
                              BoxShadow(
                                color: palette.badgeBg.withValues(alpha: 0.14),
                                blurRadius: 16,
                                offset: const Offset(0, 4),
                              ),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  color: palette.badgeBg,
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  widget.icon ?? palette.defaultIcon,
                                  size: 18,
                                  color: palette.badgeFg,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Flexible(
                                child: Text(
                                  widget.message,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: widget.theme.textTheme.bodyMedium
                                      ?.copyWith(
                                        color: palette.onContainer,
                                        fontWeight: FontWeight.w600,
                                        height: 1.3,
                                      ),
                                ),
                              ),
                              if (widget.actionLabel != null &&
                                  widget.onAction != null) ...[
                                const SizedBox(width: 10),
                                TextButton(
                                  onPressed: () {
                                    DropNetToast.dismiss();
                                    widget.onAction?.call();
                                  },
                                  style: TextButton.styleFrom(
                                    foregroundColor: palette.badgeBg,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 6,
                                    ),
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  child: Text(
                                    widget.actionLabel!,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
