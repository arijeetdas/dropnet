import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/state/app_state.dart';
import '../../widgets/expressive_loader.dart';
import '../../widgets/onboarding_background.dart';
import '../onboarding/welcome_screen.dart' show OnboardingActionButton;

class PermissionScreen extends ConsumerStatefulWidget {
  const PermissionScreen({super.key});

  @override
  ConsumerState<PermissionScreen> createState() => _PermissionScreenState();
}

class _PermissionScreenState extends ConsumerState<PermissionScreen> {
  Timer? _poll;
  bool _checking = false;
  bool _granted = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkAndMaybeProceed();
    });
    _startPolling();
  }

  void _startPolling() {
    _poll = Timer.periodic(const Duration(seconds: 2), (_) async {
      await _checkAndMaybeProceed();
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _checkAndMaybeProceed() async {
    if (kIsWeb || !Platform.isAndroid) {
      if (mounted) GoRouter.of(context).go('/receive');
      return;
    }
    final granted = await _hasRequiredAndroidStorageAccess();
    if (mounted) {
      setState(() => _granted = granted);
    }
  }

  Future<void> _requestPermission() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final controller = ref.read(appControllerProvider.notifier);
      await controller.ensureStoragePermission(
        openSettingsIfDenied: true,
        targetPath: '/storage/emulated/0/Download/DropNet',
      );
      await _checkAndMaybeProceed();
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<bool> _hasRequiredAndroidStorageAccess() async {
    final manage = await Permission.manageExternalStorage.status;
    if (manage.isGranted) {
      return true;
    }

    final storage = await Permission.storage.status;
    return storage.isGranted;
  }

  Future<void> _continueToApp() async {
    // Re-check at the moment the 8-second animation ends, so we never navigate
    // without confirmed permission (the poll may have updated _granted, but we
    // verify one final time).
    if (!kIsWeb && Platform.isAndroid) {
      final stillGranted = await _hasRequiredAndroidStorageAccess();
      if (!stillGranted || !mounted) return;
    }
    try {
      await ref
          .read(appControllerProvider.notifier)
          .setDownloadDirectory('/storage/emulated/0/Download/DropNet');
    } catch (_) {}
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('onboarding.completed', true);
    if (mounted) {
      GoRouter.of(context).go('/receive');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      // No AppBar — heading lives above the SVG inside the body.
      body: Stack(
        fit: StackFit.expand,
        children: [
          // ── Animated blob background ─────────────────────────────────────
          const OnboardingBackground(),
          // ── Foreground content ───────────────────────────────────────────
          Center(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // ── Screen heading (was AppBar title) ─────────────────
                    Text(
                      'Permissions required',
                      style: theme.textTheme.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w900,
                        color: theme.colorScheme.primary,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 24),
                    // ── Illustration ──────────────────────────────────────
                    ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: SizedBox(
                        height: 160,
                        child: SvgPicture.asset(
                          'assets/onboarding/permissions.svg',
                          fit: BoxFit.contain,
                        ),
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      'Storage Access Needed',
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'DropNet needs access to your device storage to save received files and to share files from your device. The app works completely offline and does not collect or upload your data.',
                      style: theme.textTheme.bodyMedium,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 20),
                    // ── Grant permission button (disappears when granted) ──
                    AnimatedSize(
                      duration: const Duration(milliseconds: 300),
                      curve: Curves.easeInOut,
                      child: !_granted
                          ? Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                FilledButton(
                                  onPressed: _checking ? null : _requestPermission,
                                  child: _checking
                                      ? SizedBox(
                                          width: 24,
                                          height: 24,
                                          child: ExpressiveLoader(
                                            color: theme.colorScheme.primary,
                                          ),
                                        )
                                      : const Text('Grant permission'),
                                ),
                                const SizedBox(height: 12),
                              ],
                            )
                          : const SizedBox.shrink(),
                    ),
                    // ── Enter button — enabled only when permission granted ─
                    OnboardingActionButton(
                      label: 'Enter',
                      enabled: _granted,
                      onPressed: _continueToApp,
                      loadingDuration: const Duration(seconds: 5),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
