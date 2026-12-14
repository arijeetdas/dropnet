import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/state/app_state.dart';
import '../../core/utils/dialog_utils.dart';
import 'transfer_session_presenter.dart';
import 'widgets/transfer_session_view.dart';

class TransferSessionScreen extends ConsumerStatefulWidget {
  const TransferSessionScreen({super.key});

  @override
  ConsumerState<TransferSessionScreen> createState() =>
      _TransferSessionScreenState();
}

class _TransferSessionScreenState extends ConsumerState<TransferSessionScreen> {
  Timer? _elapsedTicker;

  @override
  void initState() {
    super.initState();
    _elapsedTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _elapsedTicker?.cancel();
    super.dispose();
  }

  Future<void> _confirmCancel(
    BuildContext context,
    TransferSessionViewData data,
  ) async {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final confirm = await showDropNetDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        backgroundColor: colorScheme.surface,
        icon: Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: colorScheme.errorContainer,
            shape: BoxShape.circle,
          ),
          child: Icon(
            Icons.warning_amber_rounded,
            color: colorScheme.onErrorContainer,
            size: 28,
          ),
        ),
        title: Text(
          'Cancel Transfer?',
          style: theme.textTheme.headlineSmall?.copyWith(
            fontWeight: FontWeight.w800,
          ),
          textAlign: TextAlign.center,
        ),
        content: Text(
          data.isParallel
              ? 'Stop active transfers across all ${data.deviceGroups.length} devices? Partially received files will be discarded.'
              : 'Stop the active transfer session? Partially received files will be discarded.',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
        actions: [
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('Keep Going'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  style: FilledButton.styleFrom(
                    backgroundColor: colorScheme.error,
                    foregroundColor: colorScheme.onError,
                  ),
                  child: const Text('Cancel Session'),
                ),
              ),
            ],
          ),
        ],
      ),
    );

    if (confirm == true && mounted) {
      await ref
          .read(appControllerProvider.notifier)
          .cancelTransferSessions(data.sessionIds);
    }
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appControllerProvider.select(
        (s) => (
          items: s.transferSessionItems,
          parallelSendingEnabled: s.parallelSendingEnabled,
        ),
      ),
    );
    final data = TransferSessionPresenter.build(
      slice.items,
      parallelSendingEnabled: slice.parallelSendingEnabled,
    );
    if (data.allDone && (_elapsedTicker?.isActive ?? false)) {
      _elapsedTicker?.cancel();
    }

    return PopScope(
      canPop: data.allDone,
      child: TransferSessionView(
        data: data,
        onCancel: data.sessionIds.isEmpty
            ? null
            : () => _confirmCancel(context, data),
        onFinish: () {
          ref.read(appControllerProvider.notifier).closeTransferSession();
          Navigator.of(context).maybePop();
        },
      ),
    );
  }
}
