import 'package:material_ui/material_ui.dart';

import '../../../core/utils/file_utils.dart';
import '../../../core/utils/transfer_visuals.dart';
import '../../../models/transfer_model.dart';
import '../../../widgets/wavy_progress_indicators.dart';
import '../transfer_session_presenter.dart';

/// Shared Material 3 Expressive transfer screen view supporting:
/// - App-to-App / LAN Sending
/// - App-to-App / LAN Receiving
/// - Parallel Multi-Device Sending
/// optimized across mobile (< 760 px) and desktop (>= 760 px) viewports.
class TransferSessionView extends StatelessWidget {
  const TransferSessionView({
    super.key,
    required this.data,
    this.onCancel,
    this.onFinish,
  });

  static const double desktopBreakpoint = 760.0;

  final TransferSessionViewData data;
  final VoidCallback? onCancel;
  final VoidCallback? onFinish;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: colorScheme.surface,
      body: SafeArea(
        child: data.isEmpty
            ? _buildEmptyState(context)
            : LayoutBuilder(
                builder: (context, constraints) {
                  if (constraints.maxWidth >= desktopBreakpoint) {
                    return _buildDesktopLayout(
                      context,
                      leftPaneWidth: constraints.maxWidth >= 960 ? 392 : 336,
                    );
                  }
                  return _buildMobileLayout(context);
                },
              ),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Icon(
                Icons.swap_vert_rounded,
                size: 32,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Waiting for transfer…',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: colorScheme.onSurface,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Live speed, time estimates, and file progress will appear here.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopLayout(
    BuildContext context, {
    required double leftPaneWidth,
  }) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1180),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(28, 20, 28, 24),
          child: Column(
            children: [
              _buildHeaderBar(context, compact: false),
              const SizedBox(height: 18),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: leftPaneWidth,
                      child: Column(
                        children: [
                          Expanded(
                            child: SingleChildScrollView(
                              child: _buildSummaryCard(context, compact: false),
                            ),
                          ),
                          const SizedBox(height: 16),
                          _buildActionRow(context),
                        ],
                      ),
                    ),
                    const SizedBox(width: 20),
                    Expanded(
                      child: _buildQueueContainer(context, compact: false),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMobileLayout(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(
        children: [
          _buildHeaderBar(context, compact: true),
          const SizedBox(height: 12),
          _buildSummaryCard(context, compact: true),
          const SizedBox(height: 12),
          Expanded(child: _buildItemsList(context, compact: true)),
          const SizedBox(height: 12),
          _buildActionRow(context),
        ],
      ),
    );
  }

  Widget _buildHeaderBar(BuildContext context, {required bool compact}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final statusColors = _statusPalette(colorScheme);

    return Row(
      children: [
        Expanded(
          child: Row(
            children: [
              Flexible(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: statusColors.badgeBg,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(_modeIcon(), size: 16, color: statusColors.badgeFg),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          data.modeBadge,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: statusColors.badgeFg,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (!compact) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.lock_outline_rounded,
                        size: 14,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        'TLS 1.3 LAN',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: 8),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.timer_outlined,
                size: 14,
                color: colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: 5),
              Text(
                data.elapsedLabel,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colorScheme.onSurface,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSummaryCard(BuildContext context, {required bool compact}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final palette = _statusPalette(colorScheme);
    final percentText = '${(data.overallProgress * 100).toStringAsFixed(0)}%';
    final bytesText =
        '${FileUtils.formatBytes(data.doneBytes)} of ${FileUtils.formatBytes(data.totalBytes)}';

    return AnimatedContainer(
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOutCubic,
      width: double.infinity,
      padding: EdgeInsets.all(compact ? 16 : 22),
      decoration: BoxDecoration(
        color: palette.cardBg,
        borderRadius: BorderRadius.circular(compact ? 24 : 28),
        border: Border.all(color: palette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: compact ? 42 : 48,
                height: compact ? 42 : 48,
                decoration: BoxDecoration(
                  color: palette.iconBg,
                  borderRadius: BorderRadius.circular(15),
                ),
                child: data.allDone
                    ? Icon(_terminalIcon(), color: palette.iconFg, size: 24)
                    : Center(
                        child: WavyCircularProgressIndicator(
                          value: data.overallProgress,
                          size: compact ? 24.0 : 26.0,
                          color: palette.accent,
                          strokeWidth: 3.0,
                          waveAmplitude: 0.9,
                        ),
                      ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      data.headerTitle,
                      style:
                          (compact
                                  ? theme.textTheme.titleMedium
                                  : theme.textTheme.headlineSmall)
                              ?.copyWith(
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.3,
                                color: colorScheme.onSurface,
                              ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      data.headerSubtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: palette.badgeBg,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  percentText,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: palette.badgeFg,
                    fontWeight: FontWeight.w800,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
          SizedBox(height: compact ? 14 : 18),
          WavyLinearProgressIndicator(
            value: data.overallProgress,
            color: palette.accent,
            terminalColor: palette.accent,
            strokeWidth: compact ? 8.0 : 9.0,
            waveHeight: compact ? 4.0 : 4.5,
            isTerminal: data.allDone,
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  bytesText,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              Text(
                '${data.completedCount} / ${data.expectedCount} files',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          SizedBox(height: compact ? 12 : 16),
          // Fixed 3-slot telemetry strip: Speed, Time, and Files stay in their
          // dedicated tiles and never overwrite or swap with one another.
          Row(
            children: [
              Expanded(
                child: _TelemetryTile(
                  icon: Icons.speed_rounded,
                  label: data.speedCaption,
                  value: data.speedLabel,
                  compact: compact,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _TelemetryTile(
                  icon: Icons.schedule_rounded,
                  label: data.timeCaption,
                  value: data.timeLabel,
                  compact: compact,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _TelemetryTile(
                  icon: data.isParallel
                      ? Icons.devices_rounded
                      : Icons.task_alt_rounded,
                  label: data.isParallel ? 'Targets' : 'Files',
                  value: data.isParallel
                      ? '${data.deviceGroups.where((g) => g.isSuccess).length}/${data.deviceGroups.length}'
                      : '${data.completedCount}/${data.expectedCount}',
                  compact: compact,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildQueueContainer(BuildContext context, {required bool compact}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final title = data.isParallel
        ? 'Target Devices (${data.deviceGroups.length})'
        : 'Files (${data.items.length})';

    return Container(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Flexible(
                child: Text(
                  title,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: colorScheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  data.isParallel
                      ? 'Sending concurrently'
                      : (data.mode == TransferSessionMode.receiving
                            ? 'Saving to DropNet folder'
                            : 'Verified LAN stream'),
                  textAlign: TextAlign.end,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(child: _buildItemsList(context, compact: compact)),
        ],
      ),
    );
  }

  Widget _buildItemsList(BuildContext context, {required bool compact}) {
    if (data.isParallel) {
      return ListView.separated(
        itemCount: data.deviceGroups.length,
        padding: EdgeInsets.zero,
        separatorBuilder: (_, _) => const SizedBox(height: 10),
        itemBuilder: (context, index) {
          final group = data.deviceGroups[index];
          return _ParallelDeviceGroupCard(
            key: ValueKey('group:${group.deviceName}'),
            group: group,
            initiallyExpanded: data.deviceGroups.length <= 2,
            compact: compact,
          );
        },
      );
    }

    return ListView.separated(
      itemCount: data.telemetryItems.length,
      padding: EdgeInsets.zero,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final telemetry = data.telemetryItems[index];
        return _TransferFileItemCard(
          key: ValueKey(telemetry.item.id),
          telemetry: telemetry,
          compact: compact,
        );
      },
    );
  }

  Widget _buildActionRow(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final percentText = '${(data.overallProgress * 100).toStringAsFixed(0)}%';
    final buttonStyle = theme.textTheme.labelLarge?.copyWith(
      fontWeight: FontWeight.w700,
      fontSize: 15,
    );

    if (data.allDone) {
      return SizedBox(
        width: double.infinity,
        height: 52,
        child: FilledButton.icon(
          onPressed: onFinish,
          icon: const Icon(Icons.check_rounded, size: 20),
          label: const Text('Finish Session'),
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.primary,
            foregroundColor: colorScheme.onPrimary,
            textStyle: buttonStyle,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        Expanded(
          flex: 2,
          child: SizedBox(
            height: 52,
            child: OutlinedButton(
              onPressed: onCancel,
              style: OutlinedButton.styleFrom(
                foregroundColor: colorScheme.error,
                side: BorderSide(
                  color: colorScheme.error.withValues(alpha: 0.45),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                textStyle: buttonStyle,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.close_rounded, size: 18),
                  SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      'Cancel',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 3,
          child: SizedBox(
            height: 52,
            child: FilledButton.tonal(
              onPressed: null,
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                textStyle: buttonStyle,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
              child: Text(
                'Transferring $percentText',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: buttonStyle?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  IconData _modeIcon() {
    if (data.allDone) return _terminalIcon();
    return switch (data.mode) {
      TransferSessionMode.sending => Icons.north_east_rounded,
      TransferSessionMode.receiving => Icons.south_west_rounded,
      TransferSessionMode.parallelSending => Icons.hub_rounded,
      TransferSessionMode.mixed => Icons.swap_vert_rounded,
    };
  }

  IconData _terminalIcon() {
    if (data.isCanceled) return Icons.cancel_outlined;
    if (data.hasErrors) return Icons.warning_amber_rounded;
    return Icons.check_circle_rounded;
  }

  _StatusPalette _statusPalette(ColorScheme colorScheme) {
    if (data.allDone && data.isCanceled) {
      return _StatusPalette(
        cardBg: colorScheme.surfaceContainerLow,
        border: colorScheme.outlineVariant.withValues(alpha: 0.6),
        iconBg: colorScheme.surfaceContainerHigh,
        iconFg: colorScheme.onSurfaceVariant,
        badgeBg: colorScheme.surfaceContainerHigh,
        badgeFg: colorScheme.onSurfaceVariant,
        accent: colorScheme.outline,
      );
    }
    if (data.allDone && data.hasErrors) {
      return _StatusPalette(
        cardBg: colorScheme.errorContainer.withValues(alpha: 0.25),
        border: colorScheme.error.withValues(alpha: 0.45),
        iconBg: colorScheme.errorContainer,
        iconFg: colorScheme.onErrorContainer,
        badgeBg: colorScheme.errorContainer,
        badgeFg: colorScheme.onErrorContainer,
        accent: colorScheme.error,
      );
    }
    if (data.allDone) {
      return _StatusPalette(
        cardBg: colorScheme.primaryContainer.withValues(alpha: 0.35),
        border: colorScheme.primary.withValues(alpha: 0.35),
        iconBg: colorScheme.primaryContainer,
        iconFg: colorScheme.onPrimaryContainer,
        badgeBg: colorScheme.primaryContainer,
        badgeFg: colorScheme.onPrimaryContainer,
        accent: colorScheme.primary,
      );
    }
    if (data.isParallel) {
      return _StatusPalette(
        cardBg: colorScheme.surfaceContainerLow,
        border: colorScheme.outlineVariant.withValues(alpha: 0.5),
        iconBg: colorScheme.tertiaryContainer,
        iconFg: colorScheme.onTertiaryContainer,
        badgeBg: colorScheme.tertiaryContainer,
        badgeFg: colorScheme.onTertiaryContainer,
        accent: colorScheme.primary,
      );
    }
    if (data.mode == TransferSessionMode.receiving) {
      return _StatusPalette(
        cardBg: colorScheme.surfaceContainerLow,
        border: colorScheme.outlineVariant.withValues(alpha: 0.5),
        iconBg: colorScheme.secondaryContainer,
        iconFg: colorScheme.onSecondaryContainer,
        badgeBg: colorScheme.secondaryContainer,
        badgeFg: colorScheme.onSecondaryContainer,
        accent: colorScheme.primary,
      );
    }
    return _StatusPalette(
      cardBg: colorScheme.surfaceContainerLow,
      border: colorScheme.outlineVariant.withValues(alpha: 0.5),
      iconBg: colorScheme.primaryContainer,
      iconFg: colorScheme.onPrimaryContainer,
      badgeBg: colorScheme.primaryContainer,
      badgeFg: colorScheme.onPrimaryContainer,
      accent: colorScheme.primary,
    );
  }
}

class _StatusPalette {
  const _StatusPalette({
    required this.cardBg,
    required this.border,
    required this.iconBg,
    required this.iconFg,
    required this.badgeBg,
    required this.badgeFg,
    required this.accent,
  });

  final Color cardBg;
  final Color border;
  final Color iconBg;
  final Color iconFg;
  final Color badgeBg;
  final Color badgeFg;
  final Color accent;
}

class _TelemetryTile extends StatelessWidget {
  const _TelemetryTile({
    required this.icon,
    required this.label,
    required this.value,
    required this.compact,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 10 : 12,
        vertical: compact ? 9 : 11,
      ),
      decoration: BoxDecoration(
        color: colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 13, color: colorScheme.onSurfaceVariant),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style:
                (compact
                        ? theme.textTheme.labelLarge
                        : theme.textTheme.titleSmall)
                    ?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w800,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
          ),
        ],
      ),
    );
  }
}

class _ParallelDeviceGroupCard extends StatefulWidget {
  const _ParallelDeviceGroupCard({
    super.key,
    required this.group,
    required this.initiallyExpanded,
    required this.compact,
  });

  final TransferDeviceGroupViewData group;
  final bool initiallyExpanded;
  final bool compact;

  @override
  State<_ParallelDeviceGroupCard> createState() =>
      _ParallelDeviceGroupCardState();
}

class _ParallelDeviceGroupCardState extends State<_ParallelDeviceGroupCard> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final group = widget.group;

    final statusColor = group.isSuccess
        ? colorScheme.primary
        : (group.isFailure ? colorScheme.error : colorScheme.primary);

    return Container(
      decoration: BoxDecoration(
        color: widget.compact
            ? colorScheme.surfaceContainerLow
            : colorScheme.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: group.isFailure
              ? colorScheme.error.withValues(alpha: 0.4)
              : colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Column(
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            borderRadius: BorderRadius.circular(22),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: group.isFailure
                              ? colorScheme.errorContainer
                              : colorScheme.primaryContainer.withValues(
                                  alpha: 0.65,
                                ),
                          borderRadius: BorderRadius.circular(13),
                        ),
                        child: Icon(
                          group.isSuccess
                              ? Icons.check_rounded
                              : (group.isFailure
                                    ? Icons.error_outline_rounded
                                    : Icons.devices_rounded),
                          size: 20,
                          color: group.isFailure
                              ? colorScheme.onErrorContainer
                              : colorScheme.onPrimaryContainer,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              group.deviceName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                color: colorScheme.onSurface,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${group.completedCount}/${group.totalCount} files • ${FileUtils.formatBytes(group.doneBytes)} / ${FileUtils.formatBytes(group.totalBytes)}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(
                        _expanded
                            ? Icons.expand_less_rounded
                            : Icons.expand_more_rounded,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  WavyLinearProgressIndicator(
                    value: group.progress,
                    color: statusColor,
                    terminalColor: statusColor,
                    strokeWidth: 6.0,
                    waveHeight: 3.0,
                    isTerminal: group.isTerminal,
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            _MetricPill(
                              icon: Icons.speed_rounded,
                              text: group.speedText,
                            ),
                            _MetricPill(
                              icon: Icons.schedule_rounded,
                              text: group.isTerminal
                                  ? group.statusLabel
                                  : group.etaText,
                            ),
                            if (!group.isTerminal &&
                                group.status != TransferStatus.transferring)
                              Text(
                                group.statusLabel,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${(group.progress * 100).toStringAsFixed(0)}%',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: statusColor,
                          fontWeight: FontWeight.w800,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) ...[
            Divider(
              height: 1,
              color: colorScheme.outlineVariant.withValues(alpha: 0.4),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              child: Column(
                children: [
                  for (var i = 0; i < group.items.length; i++) ...[
                    if (i > 0) const SizedBox(height: 8),
                    _TransferFileItemCard(
                      key: ValueKey('peer_item:${group.items[i].item.id}'),
                      telemetry: group.items[i],
                      compact: true,
                      showPeerInSubtitle: false,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TransferFileItemCard extends StatelessWidget {
  const _TransferFileItemCard({
    super.key,
    required this.telemetry,
    required this.compact,
    this.showPeerInSubtitle = true,
  });

  final TransferItemTelemetry telemetry;
  final bool compact;
  final bool showPeerInSubtitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final item = telemetry.item;
    final accent = TransferVisuals.accentColor(context, item.fileName);

    final subtitle = showPeerInSubtitle
        ? '${item.direction == TransferDirection.sent ? 'To' : 'From'} ${item.deviceName} • ${FileUtils.formatBytes(item.size)}'
        : '${TransferVisuals.kindLabel(item.fileName)} • ${FileUtils.formatBytes(item.size)}';

    final statusColor = telemetry.isFailure
        ? colorScheme.error
        : (telemetry.isSuccess ? colorScheme.primary : colorScheme.primary);

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 12 : 14,
        vertical: compact ? 10 : 12,
      ),
      decoration: BoxDecoration(
        color: compact ? colorScheme.surfaceContainerLow : colorScheme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: telemetry.isFailure
              ? colorScheme.error.withValues(alpha: 0.4)
              : colorScheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              TransferVisuals.iconForName(item.fileName),
              color: accent,
              size: 20,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                if (item.status == TransferStatus.transferring)
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      _MetricPill(
                        icon: Icons.speed_rounded,
                        text: telemetry.speedText,
                      ),
                      _MetricPill(
                        icon: Icons.schedule_rounded,
                        text: telemetry.etaText,
                      ),
                    ],
                  )
                else
                  Text(
                    telemetry.statusLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: statusColor,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                if (item.errorMessage != null &&
                    item.errorMessage!.trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.errorContainer.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      item.errorMessage!,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colorScheme.onErrorContainer,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 10),
          WavyCircularProgressIndicator(
            value: telemetry.progressFraction,
            isCompleted: telemetry.isSuccess,
            isFailed: telemetry.isFailure,
            size: 32.0,
            color: telemetry.isFailure ? colorScheme.error : accent,
          ),
        ],
      ),
    );
  }
}

class _MetricPill extends StatelessWidget {
  const _MetricPill({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: colorScheme.onSurfaceVariant),
          const SizedBox(width: 4),
          Text(
            text,
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurface,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}
