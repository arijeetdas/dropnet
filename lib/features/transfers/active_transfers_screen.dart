import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/app_state.dart';
import '../../widgets/transfer_progress_card.dart';

class ActiveTransfersScreen extends ConsumerWidget {
  const ActiveTransfersScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(appControllerProvider);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Active Transfers'),
        leading: Padding(
          padding: const EdgeInsets.all(8.0),
          child: IconButton.filledTonal(
            icon: const Icon(Icons.arrow_back_rounded),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
        ),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: state.activeTransfers.isEmpty
                ? const Center(child: Text('No active transfers.'))
                : ListView.separated(
                    itemCount: state.activeTransfers.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (context, index) {
                      final transfer = state.activeTransfers[index];
                      return TransferProgressCard(
                        transfer: transfer,
                        onCancel: () => ref
                            .read(appControllerProvider.notifier)
                            .cancelTransfer(transfer.id),
                      );
                    },
                  ),
          ),
        ),
      ),
    );
  }
}
