import 'package:material_ui/material_ui.dart';

import '../core/utils/file_utils.dart';
import '../core/utils/transfer_visuals.dart';
import '../models/transfer_model.dart';
import 'speed_indicator.dart';
import 'wavy_progress_indicators.dart';

class TransferProgressCard extends StatelessWidget {
  const TransferProgressCard({
    super.key,
    required this.transfer,
    this.onCancel,
  });

  final TransferModel transfer;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final progress = transfer.progress.clamp(0.0, 1.0).toDouble();
    final progressLabel = '${(progress * 100).toStringAsFixed(1)}%';
    final accent = TransferVisuals.accentColor(context, transfer.fileName);

    return Card(
      elevation: 0,
      color: colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(
          color: colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Icon(
                      TransferVisuals.iconForName(transfer.fileName),
                      color: accent,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          transfer.fileName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${transfer.direction == TransferDirection.sent ? 'Sending to' : 'Receiving from'} ${transfer.deviceName}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (transfer.verified)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                      decoration: BoxDecoration(
                        color: colorScheme.primaryContainer.withValues(alpha: 0.55),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.verified_rounded, size: 16),
                          SizedBox(width: 6),
                          Text('Verified'),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _TransferMetaPill(label: TransferVisuals.kindLabel(transfer.fileName)),
                  _TransferMetaPill(label: FileUtils.formatBytes(transfer.size.toDouble())),
                  _TransferMetaPill(label: _statusLabel(transfer.status)),
                ],
              ),
              const SizedBox(height: 14),
              WavyLinearProgressIndicator(
                value: progress,
                color: accent,
                strokeWidth: 7.0,
                waveHeight: 3.5,
                isTerminal: transfer.status == TransferStatus.completed ||
                    transfer.status == TransferStatus.failed ||
                    transfer.status == TransferStatus.canceled,
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    progressLabel,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  Text(
                    '${FileUtils.formatBytes(transfer.size * progress)} / ${FileUtils.formatBytes(transfer.size)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              SpeedIndicator(
                currentSpeed: transfer.speed,
                eta: transfer.eta,
              ),
              if (transfer.status == TransferStatus.transferring && onCancel != null) ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: onCancel,
                    icon: const Icon(Icons.cancel_outlined),
                    label: const Text('Cancel'),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
  }

  String _statusLabel(TransferStatus status) {
    return switch (status) {
      TransferStatus.pending => 'Pending',
      TransferStatus.connecting => 'Connecting',
      TransferStatus.transferring => 'Transferring',
      TransferStatus.paused => 'Paused',
      TransferStatus.completed => 'Completed',
      TransferStatus.canceled => 'Canceled',
      TransferStatus.failed => 'Failed',
    };
  }
}

class _TransferMetaPill extends StatelessWidget {
  const _TransferMetaPill({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(label),
    );
  }
}
