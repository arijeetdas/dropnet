import 'package:material_ui/material_ui.dart';

import '../../../core/utils/transfer_visuals.dart';
import '../incoming_transfer_request_presenter.dart';

/// Shared, pure UI widget for incoming transfer requests (both App-to-App and
/// Web-to-App, and both modal prompt & request queue cards).
///
/// Follows DropNet's Material 3 surface language (`surface`,
/// `surfaceContainerLow`, `1px` `outlineVariant` borders, tonal chips) with
/// responsive mobile & desktop layouts and zero business logic inside.
class IncomingTransferRequestView extends StatelessWidget {
  const IncomingTransferRequestView({
    super.key,
    required this.data,
    required this.onAccept,
    required this.onReject,
    this.remainingSeconds,
    this.totalTimeoutSeconds,
    this.isQueueCard = false,
  });

  static const double desktopBreakpoint = 720.0;

  final IncomingTransferRequestViewData data;
  final VoidCallback? onAccept;
  final VoidCallback? onReject;
  final int? remainingSeconds;
  final int? totalTimeoutSeconds;
  final bool isQueueCard;

  bool get _isWeb => data.channel == IncomingTransferChannel.webToApp;
  bool get _isExpired =>
      data.supportsCountdownTimeout &&
      remainingSeconds != null &&
      remainingSeconds! <= 0;

  @override
  Widget build(BuildContext context) {
    final accent = TransferVisuals.accentColor(context, data.fileName);

    if (isQueueCard) {
      return _buildQueueCard(context, accent);
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = constraints.maxWidth >= desktopBreakpoint;
        if (isDesktop) {
          return _buildDesktopDialogSurface(context, accent);
        }
        return _buildMobileFullScreen(context, accent);
      },
    );
  }

  Widget _buildMobileFullScreen(BuildContext context, Color accent) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _buildTopMetaRow(context),
                        const SizedBox(height: 18),
                        Text(
                          data.headline,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.3,
                            color: colorScheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          data.subtitle,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 20),
                        _buildPayloadCard(context, accent),
                        if (data.batchBannerText != null) ...[
                          const SizedBox(height: 12),
                          _buildBatchBanner(context),
                        ],
                        if (_showCountdownBar) ...[
                          const SizedBox(height: 14),
                          _buildCountdownBar(context),
                        ],
                        const SizedBox(height: 16),
                        _buildDetailsCard(context),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Container(
              decoration: BoxDecoration(
                color: colorScheme.surface,
                border: Border(
                  top: BorderSide(
                    color: colorScheme.outlineVariant.withValues(alpha: 0.45),
                  ),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: _buildActionButtons(context, compact: false),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopDialogSurface(BuildContext context, Color accent) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780, maxHeight: 680),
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
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 22, 28, 16),
                child: _buildTopMetaRow(context),
              ),
              Divider(
                height: 1,
                color: colorScheme.outlineVariant.withValues(alpha: 0.4),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(28, 22, 28, 22),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        flex: 5,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              data.headline,
                              style: theme.textTheme.headlineSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.4,
                                color: colorScheme.onSurface,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              data.subtitle,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                height: 1.4,
                              ),
                            ),
                            const SizedBox(height: 18),
                            _buildPayloadCard(context, accent),
                            if (data.batchBannerText != null) ...[
                              const SizedBox(height: 12),
                              _buildBatchBanner(context),
                            ],
                            if (_showCountdownBar) ...[
                              const SizedBox(height: 16),
                              _buildCountdownBar(context),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 24),
                      Expanded(
                        flex: 6,
                        child: _buildDetailsCard(context),
                      ),
                    ],
                  ),
                ),
              ),
              Divider(
                height: 1,
                color: colorScheme.outlineVariant.withValues(alpha: 0.4),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 16, 28, 20),
                child: Row(
                  children: [
                    Icon(
                      _isWeb ? Icons.language_rounded : Icons.lock_outline_rounded,
                      size: 16,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _isWeb
                            ? 'Local network HTTPS upload from browser'
                            : 'Encrypted local network transfer',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 16),
                    SizedBox(
                      width: 272,
                      child: _buildActionButtons(context, compact: false),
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

  Widget _buildQueueCard(BuildContext context, Color accent) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isDangerZone =
        data.supportsCountdownTimeout &&
        remainingSeconds != null &&
        remainingSeconds! <= 10;

    return Card(
      elevation: 0,
      color: colorScheme.surfaceContainerLow,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(
          color: isDangerZone
              ? colorScheme.error.withValues(alpha: 0.5)
              : colorScheme.outlineVariant.withValues(alpha: 0.4),
          width: isDangerZone ? 1.5 : 1.0,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildTopMetaRow(context),
            const SizedBox(height: 14),
            _buildPayloadCard(context, accent),
            if (data.batchBannerText != null) ...[
              const SizedBox(height: 10),
              _buildBatchBanner(context),
            ],
            const SizedBox(height: 12),
            _buildDetailsCard(context, condensed: true),
            if (_showCountdownBar) ...[
              const SizedBox(height: 12),
              _buildCountdownBar(context),
            ],
            const SizedBox(height: 16),
            _buildActionButtons(context, compact: true),
          ],
        ),
      ),
    );
  }

  Widget _buildTopMetaRow(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    final chipBg = _isWeb
        ? colorScheme.secondaryContainer
        : colorScheme.primaryContainer;
    final chipFg = _isWeb
        ? colorScheme.onSecondaryContainer
        : colorScheme.onPrimaryContainer;

    final countdown = remainingSeconds;
    final isDanger = countdown != null && countdown <= 10;

    return SizedBox(
      width: double.infinity,
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: chipBg,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _isWeb ? Icons.language_rounded : Icons.devices_rounded,
                    size: 15,
                    color: chipFg,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    data.channelLabel,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: chipFg,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                data.transportBadge,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        if (data.supportsCountdownTimeout && countdown != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: isDanger
                  ? colorScheme.errorContainer
                  : colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.schedule_rounded,
                  size: 14,
                  color: isDanger
                      ? colorScheme.onErrorContainer
                      : colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 5),
                Text(
                  countdown <= 0 ? 'Expired' : '${countdown}s left',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: isDanger
                        ? colorScheme.onErrorContainer
                        : colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildPayloadCard(BuildContext context, Color accent) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 50,
            height: 50,
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(
              data.isBatch
                  ? Icons.folder_zip_outlined
                  : TransferVisuals.iconForName(data.fileName),
              color: accent,
              size: 25,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  data.payloadTitle,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: colorScheme.onSurface,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                Text(
                  data.payloadSubtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          if (data.isBatch && data.batchFileCount != null) ...[
            const SizedBox(width: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '${data.batchIndex ?? 1}/${data.batchFileCount}',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurface,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBatchBanner(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.layers_outlined,
            size: 18,
            color: colorScheme.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              data.batchBannerText!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                height: 1.35,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  bool get _showCountdownBar =>
      data.supportsCountdownTimeout &&
      remainingSeconds != null &&
      totalTimeoutSeconds != null &&
      totalTimeoutSeconds! > 0;

  Widget _buildCountdownBar(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final rem = (remainingSeconds ?? 0).clamp(0, totalTimeoutSeconds!);
    final progress = (rem / totalTimeoutSeconds!).clamp(0.0, 1.0);
    final isDanger = rem <= 10;

    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: LinearProgressIndicator(
        value: progress,
        minHeight: 5,
        backgroundColor: colorScheme.surfaceContainerHigh,
        valueColor: AlwaysStoppedAnimation<Color>(
          isDanger ? colorScheme.error : colorScheme.primary,
        ),
      ),
    );
  }

  Widget _buildDetailsCard(BuildContext context, {bool condensed = false}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final items = condensed
        ? data.details.take(5).toList(growable: false)
        : data.details;

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                indent: 48,
                color: colorScheme.outlineVariant.withValues(alpha: 0.3),
              ),
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: 16,
                vertical: condensed ? 11 : 13,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    items[i].icon,
                    size: 18,
                    color: colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 14),
                  SizedBox(
                    width: 108,
                    child: Text(
                      items[i].label,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      items[i].value,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colorScheme.onSurface,
                        fontWeight: FontWeight.w600,
                        fontFeatures: items[i].isMonospace
                            ? const [FontFeature.tabularFigures()]
                            : null,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActionButtons(BuildContext context, {required bool compact}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final buttonTextStyle = theme.textTheme.labelLarge?.copyWith(
      fontWeight: FontWeight.w700,
      fontSize: 15,
    );
    final verticalPad = compact ? 13.0 : 15.0;

    return Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            onPressed: _isExpired ? null : onReject,
            icon: const Icon(Icons.close_rounded, size: 18),
            label: Text(data.rejectLabel),
            style: OutlinedButton.styleFrom(
              foregroundColor: colorScheme.error,
              side: BorderSide(
                color: colorScheme.error.withValues(alpha: 0.45),
              ),
              padding: EdgeInsets.symmetric(vertical: verticalPad),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              textStyle: buttonTextStyle,
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 1,
          child: FilledButton.icon(
            onPressed: _isExpired ? null : onAccept,
            icon: const Icon(Icons.check_rounded, size: 18),
            label: Text(data.acceptLabel),
            style: FilledButton.styleFrom(
              backgroundColor: colorScheme.primary,
              foregroundColor: colorScheme.onPrimary,
              padding: EdgeInsets.symmetric(vertical: verticalPad),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              textStyle: buttonTextStyle,
            ),
          ),
        ),
      ],
    );
  }
}
