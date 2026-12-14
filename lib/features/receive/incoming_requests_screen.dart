import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state/app_state.dart';
import '../../widgets/pairing_code_dialog.dart';
import 'incoming_transfer_request_presenter.dart';
import 'widgets/incoming_transfer_request_view.dart';

class IncomingRequestsScreen extends ConsumerStatefulWidget {
  const IncomingRequestsScreen({super.key});

  @override
  ConsumerState<IncomingRequestsScreen> createState() =>
      _IncomingRequestsScreenState();
}

class _IncomingRequestsScreenState
    extends ConsumerState<IncomingRequestsScreen> {
  Timer? _updateTimer;

  @override
  void initState() {
    super.initState();
    _updateTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final state = ref.read(appControllerProvider);
      if (state.pendingIncomingRequests.isNotEmpty ||
          state.pendingWebIncomingUploads.isNotEmpty) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appControllerProvider);
    final controller = ref.read(appControllerProvider.notifier);
    final timeoutSeconds = state.incomingRequestTimeoutSeconds;
    final queue = IncomingTransferRequestLogic.buildUnifiedQueue(state);

    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Scaffold(
      backgroundColor: colorScheme.surface,
      body: CustomScrollView(
        slivers: [
          SliverAppBar.medium(
            title: const Text('Incoming Requests'),
            pinned: true,
            leading: Padding(
              padding: const EdgeInsets.all(8.0),
              child: IconButton.filledTonal(
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
            ),
          ),
          if (queue.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.inbox_rounded,
                      size: 40,
                      color: colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'No incoming requests',
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
              sliver: SliverToBoxAdapter(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 780),
                    child: Column(
                      children: [
                        for (var i = 0; i < queue.length; i++) ...[
                          if (i > 0) const SizedBox(height: 14),
                          _buildQueueItem(
                            context,
                            entry: queue[i],
                            timeoutSeconds: timeoutSeconds,
                            controller: controller,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildQueueItem(
    BuildContext context, {
    required IncomingRequestQueueEntry entry,
    required int timeoutSeconds,
    required AppController controller,
  }) {
    final remaining = IncomingTransferRequestLogic.remainingTime(
      entry.viewData,
      timeoutSeconds,
    );
    final isExpired = remaining != null && remaining.isNegative;
    final secondsRemaining = remaining?.inSeconds.clamp(0, timeoutSeconds);

    if (isExpired && entry.appRequest != null) {
      final expiredId = entry.appRequest!.id;
      Future.microtask(() {
        if (mounted) {
          controller.rejectIncomingRequest(expiredId);
        }
      });
    }

    return IncomingTransferRequestView(
      data: entry.viewData,
      isQueueCard: true,
      remainingSeconds: secondsRemaining,
      totalTimeoutSeconds: entry.viewData.supportsCountdownTimeout
          ? timeoutSeconds
          : null,
      onAccept: isExpired ? null : () => _handleAccept(entry),
      onReject: isExpired ? null : () => _handleReject(entry),
    );
  }

  Future<void> _handleAccept(IncomingRequestQueueEntry entry) async {
    final controller = ref.read(appControllerProvider.notifier);

    if (entry.webRequest != null) {
      controller.approveWebIncomingUpload(entry.webRequest!.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Web upload accepted'),
            duration: Duration(seconds: 2),
          ),
        );
      }
      return;
    }

    final appReq = entry.appRequest;
    if (appReq == null) return;

    if (entry.viewData.requiresVerification) {
      final codeApproved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => PairingCodeDialog(
          deviceName: appReq.fromDeviceName,
          fileName: appReq.fileName,
          expectedCode: appReq.pairingCode,
        ),
      );
      if (!mounted || codeApproved != true) return;
    }

    controller.approveIncomingRequest(appReq.id);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Request approved'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }

  void _handleReject(IncomingRequestQueueEntry entry) {
    final controller = ref.read(appControllerProvider.notifier);
    if (entry.webRequest != null) {
      controller.rejectWebIncomingUpload(entry.webRequest!.id);
    } else if (entry.appRequest != null) {
      controller.rejectIncomingRequest(entry.appRequest!.id);
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Request rejected'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }
}
