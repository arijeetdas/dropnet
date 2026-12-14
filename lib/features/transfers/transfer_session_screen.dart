import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/state/app_state.dart';
import '../../core/utils/dialog_utils.dart';
import 'transfer_session_presenter.dart';
import 'widgets/cancel_transfer_dialog.dart';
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
    final confirm = await showDropNetDialog<bool>(
      context: context,
      builder: (dialogContext) => CancelTransferDialog(
        isParallel: data.isParallel,
        deviceCount: data.deviceGroups.length,
        onKeepGoing: () => Navigator.of(dialogContext).pop(false),
        onCancelSession: () => Navigator.of(dialogContext).pop(true),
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
