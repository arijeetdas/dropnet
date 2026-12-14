import 'dart:async';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:dynamic_color/dynamic_color.dart';

import 'core/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:permission_handler/permission_handler.dart';
import 'core/platform/app_shortcut_service.dart';
import 'core/utils/dialog_utils.dart';
import 'widgets/expressive_loader.dart';
import 'core/networking/web_server_service.dart';
import 'models/transfer_model.dart';
import 'features/analytics/analytics_screen.dart';
import 'features/history/history_screen.dart';
import 'features/home/home_screen.dart';
import 'features/receive/receive_screen.dart';
import 'features/receive/apk_preview_screen.dart';
import 'features/receive/received_file_screen.dart';
import 'features/receive/shared_text_screen.dart';
import 'features/receive/incoming_requests_screen.dart';
import 'features/receive/incoming_transfer_request_presenter.dart';
import 'features/receive/widgets/incoming_transfer_request_view.dart';
import 'features/send/send_files_screen.dart';
import 'features/settings/favorite_devices_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/settings/advanced_settings.dart';
import 'features/settings/private_networks_screen.dart';
import 'features/transfers/active_transfers_screen.dart';
import 'features/transfers/transfer_session_screen.dart';
import 'features/web_mode/web_mode_screen.dart';
import 'features/onboarding/welcome_screen.dart';
import 'features/onboarding/permission_screen.dart';
import 'widgets/adaptive_nav_scaffold.dart';
import 'widgets/pairing_code_dialog.dart';
import 'widgets/tab_shell_scope.dart';

final _rootNavigatorKey = GlobalKey<NavigatorState>();

final _router = GoRouter(
  navigatorKey: _rootNavigatorKey,
  initialLocation: '/welcome',
  routes: [
    GoRoute(path: '/', builder: (context, state) => const HomeScreen()),
    GoRoute(
      path: '/welcome',
      builder: (context, state) => const WelcomeScreen(),
    ),
    GoRoute(
      path: '/permission',
      builder: (context, state) => const PermissionScreen(),
    ),
    StatefulShellRoute.indexedStack(
      builder: (context, state, navigationShell) =>
          _TabShellScaffold(navigationShell: navigationShell),
      branches: [
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/receive',
              pageBuilder: (context, state) =>
                  const NoTransitionPage(child: ReceiveScreen(embedded: true)),
            ),
          ],
        ),
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/send',
              pageBuilder: (context, state) => const NoTransitionPage(
                child: SendFilesScreen(embedded: true),
              ),
            ),
          ],
        ),
        StatefulShellBranch(
          routes: [
            GoRoute(
              path: '/web',
              pageBuilder: (context, state) =>
                  const NoTransitionPage(child: WebModeScreen(embedded: true)),
            ),
          ],
        ),
      ],
    ),
    GoRoute(
      path: '/transfers',
      builder: (context, state) => const ActiveTransfersScreen(),
    ),
    GoRoute(
      path: '/transfer-session',
      builder: (context, state) => const TransferSessionScreen(),
    ),
    GoRoute(
      path: '/history',
      builder: (context, state) => const HistoryScreen(),
    ),
    GoRoute(
      path: '/analytics',
      builder: (context, state) => const AnalyticsScreen(),
    ),
    GoRoute(
      path: '/settings',
      builder: (context, state) => const SettingsScreen(),
    ),
    GoRoute(
      path: '/settings/favorites',
      builder: (context, state) => const FavoriteDevicesScreen(),
    ),
    GoRoute(
      path: '/settings/advanced',
      builder: (context, state) => const AdvancedSettingsScreen(),
    ),
    GoRoute(
      path: '/settings/private-networks',
      builder: (context, state) => const PrivateNetworksScreen(),
    ),
    GoRoute(
      path: '/receive/incoming-requests',
      builder: (context, state) => const IncomingRequestsScreen(),
    ),
    GoRoute(
      path: '/shared-text',
      builder: (context, state) {
        final text = state.extra is String ? (state.extra as String) : '';
        return SharedTextScreen(text: text);
      },
    ),
    GoRoute(
      path: '/received-file',
      builder: (context, state) {
        final transfer = state.extra is TransferModel
            ? state.extra as TransferModel
            : null;
        if (transfer == null) {
          return const Scaffold(
            body: Center(child: Text('No received file to preview.')),
          );
        }
        return ReceivedFileScreen(transfer: transfer);
      },
    ),
    GoRoute(
      path: '/apk-preview',
      builder: (context, state) {
        final transfer = state.extra is TransferModel
            ? state.extra as TransferModel
            : null;
        if (transfer == null) {
          return const Scaffold(
            body: Center(child: Text('No received app to preview.')),
          );
        }
        return ApkPreviewScreen(transfer: transfer);
      },
    ),
  ],
);

class _TabShellScaffold extends StatelessWidget {
  const _TabShellScaffold({required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  @override
  Widget build(BuildContext context) {
    return AdaptiveNavScaffold(
      currentIndex: navigationShell.currentIndex,
      onDestinationSelected: (index) {
        if (index == navigationShell.currentIndex) {
          return;
        }
        navigationShell.goBranch(index);
      },
      child: TabShellScope(
        currentIndex: navigationShell.currentIndex,
        child: navigationShell,
      ),
    );
  }
}

class DropNetApp extends ConsumerStatefulWidget {
  const DropNetApp({super.key});

  @override
  ConsumerState<DropNetApp> createState() => _DropNetAppState();
}

class _DropNetAppState extends ConsumerState<DropNetApp> {
  final Set<String> _pairingDialogShownFor = {};
  final Set<String> _manualConnectDialogShownFor = {};
  final Set<String> _peerDialogShownFor = {};
  final Set<String> _cancellationNoticeShownFor = {};
  final Set<String> _manualDisconnectNoticeShownFor = {};
  final Map<String, _ActivePairingDialog> _activePairingDialogs = {};
  // Serialized queue state for unified incoming transfer approval modal
  // (App-to-App and Web-to-App). Ensures prompts never collide or drop.
  String? _activeIncomingModalKey;
  BuildContext? _activeIncomingModalContext;
  String? _activeIncomingSenderName;
  bool _incomingPumpScheduled = false;
  Timer? _incomingRetryTimer;
  // Context of the "Preparing shared files" popup while it is on screen.
  BuildContext? _sharedImportDialogContext;
  Timer? _sharedImportDialogDelay;
  bool _transferSessionOpen = false;
  bool _sharedTextOpening = false;
  bool _receivedFilePreviewOpening = false;
  bool _apkPreviewOpening = false;
  bool _globalDragActive = false;
  bool _startupRouteReady = false;
  final AppShortcutService _appShortcuts = AppShortcutService();
  StreamSubscription<AppShortcutAction>? _shortcutSub;

  bool get _supportsAppShortcuts =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(_lifecycleObserver);
    if (_supportsAppShortcuts) {
      unawaited(_appShortcuts.initialize());
      _shortcutSub = _appShortcuts.shortcutStream.listen(_handleAppShortcut);
    }
    Future<void>(() async {
      await _routeForStartup();
      if (mounted) {
        setState(() => _startupRouteReady = true);
        _scheduleIncomingModalPump();
      }

      if (_supportsAppShortcuts) {
        final pending = await _appShortcuts.consumePendingShortcut();
        if (pending != null) {
          _handleAppShortcut(pending);
        }
      }

      await ref.read(appControllerProvider.notifier).bootstrap();
      unawaited(_checkAndroidPermissionAndRedirect());
    });
  }

  late final WidgetsBindingObserver _lifecycleObserver =
      _DropNetLifecycleObserver(
        onDetached: () async {
          await ref
              .read(appControllerProvider.notifier)
              .shutdownNetworkServices();
        },
        onResume: () {
          _checkAndroidPermissionAndRedirect();
          unawaited(
            ref.read(appControllerProvider.notifier).onAppResumed(),
          );
        },
      );

  Future<void> _checkAndroidPermissionAndRedirect() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;

    final prefs = await SharedPreferences.getInstance();
    final seen = prefs.getBool('onboarding.completed') ?? false;
    if (!seen) return;

    final currentPath = _router.routeInformationProvider.value.uri.path;
    if (currentPath == '/welcome') return;

    final granted = await _hasRequiredAndroidStorageAccess();
    if (!granted) {
      if (currentPath != '/permission') {
        _router.go('/permission');
      }
    }
  }

  void _handleAppShortcut(AppShortcutAction action) {
    if (!mounted) return;
    switch (action) {
      case AppShortcutAction.settings:
        _router.push('/settings');
      case AppShortcutAction.history:
        _router.push('/history');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(_lifecycleObserver);
    _sharedImportDialogDelay?.cancel();
    _incomingRetryTimer?.cancel();
    unawaited(_shortcutSub?.cancel());
    unawaited(_appShortcuts.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final themeSettings = ref.watch(
      appControllerProvider.select(
        (state) => (
          themeMode: state.themeMode,
          themeSeed: state.themeSeed,
          useSystemAccent: state.useSystemAccent,
        ),
      ),
    );
    ref.listen<AppState>(appControllerProvider, (previous, next) {
      final incomingChanged = !identical(
        previous?.pendingIncomingRequests,
        next.pendingIncomingRequests,
      );
      final webUploadChanged = !identical(
        previous?.pendingWebIncomingUploads,
        next.pendingWebIncomingUploads,
      );
      final incomingPolicyChanged =
          previous?.showIncomingRequestList != next.showIncomingRequestList ||
          previous?.quickSaveMode != next.quickSaveMode ||
          previous?.requirePairingCodeForDirectTransfers !=
              next.requirePairingCodeForDirectTransfers;

      if (incomingChanged || webUploadChanged || incomingPolicyChanged) {
        _reconcileIncomingRequests(next);
        _scheduleIncomingModalPump();
      }
      final pairingChanged = !identical(
        previous?.pendingPairingRequests,
        next.pendingPairingRequests,
      );
      if (pairingChanged) {
        _pairingDialogShownFor.removeWhere(
          (id) => !next.pendingPairingRequests.any((request) => request.id == id),
        );
      }
      if (!identical(
        previous?.pendingManualConnectRequests,
        next.pendingManualConnectRequests,
      )) {
        _manualConnectDialogShownFor.removeWhere(
          (id) => !next.pendingManualConnectRequests.any((request) => request.id == id),
        );
      }
      if (!identical(
        previous?.pendingWebPeerRequests,
        next.pendingWebPeerRequests,
      )) {
        _peerDialogShownFor.removeWhere(
          (id) => !next.pendingWebPeerRequests.any((request) => request.id == id),
        );
      }
      if (!identical(
        previous?.pendingRecipientCancellationNotices,
        next.pendingRecipientCancellationNotices,
      )) {
        _cancellationNoticeShownFor.removeWhere(
          (id) => !next.pendingRecipientCancellationNotices.any((notice) => notice.sessionId == id),
        );
      }
      if (!identical(
        previous?.pendingManualDisconnectNotices,
        next.pendingManualDisconnectNotices,
      )) {
        _manualDisconnectNoticeShownFor.removeWhere(
          (id) => !next.pendingManualDisconnectNotices.any((notice) => notice.id == id),
        );
      }

      if (!_sharedTextOpening && next.pendingTransferPreviewTexts.isNotEmpty) {
        _sharedTextOpening = true;
        Future<void>(() async {
          try {
            while (mounted) {
              final text = ref
                  .read(appControllerProvider.notifier)
                  .consumeNextPendingTransferPreviewText();
              if (text == null) {
                break;
              }
              await _router.push('/shared-text', extra: text);
            }
          } finally {
            _sharedTextOpening = false;
          }
        });
      }

      if (!_receivedFilePreviewOpening &&
          next.pendingTransferPreviewFiles.isNotEmpty) {
        _receivedFilePreviewOpening = true;
        Future<void>(() async {
          try {
            while (mounted) {
              final transfer = ref
                  .read(appControllerProvider.notifier)
                  .consumeNextPendingTransferPreviewFile();
              if (transfer == null) {
                break;
              }
              await _router.push('/received-file', extra: transfer);
            }
          } finally {
            _receivedFilePreviewOpening = false;
          }
        });
      }

      if (!_apkPreviewOpening && next.pendingApkPreviewFiles.isNotEmpty) {
        _apkPreviewOpening = true;
        Future<void>(() async {
          try {
            while (mounted) {
              final transfer = ref
                  .read(appControllerProvider.notifier)
                  .consumeNextPendingApkPreviewFile();
              if (transfer == null) {
                break;
              }
              await _router.push('/apk-preview', extra: transfer);
            }
          } finally {
            _apkPreviewOpening = false;
          }
        });
      }

      final hasPendingSendImports =
          next.pendingSharedFilePaths.isNotEmpty ||
          next.pendingSharedTexts.isNotEmpty ||
          // Open Send as soon as a share starts importing, instead of
          // leaving the user on the Receive tab while a large file copies.
          (next.sharedImportInProgress &&
              !(previous?.sharedImportInProgress ?? false));
      if (hasPendingSendImports) {
        if (!_isSendRouteVisible()) {
          _router.go('/send');
        }
      }

      final wasImporting = previous?.sharedImportInProgress ?? false;
      if (next.sharedImportInProgress && !wasImporting) {
        _showSharedImportDialog();
      } else if (!next.sharedImportInProgress && wasImporting) {
        _closeSharedImportDialog();
      }

      final sessionStarted = next.transferSessionActive && !(previous?.transferSessionActive ?? false);
      if (sessionStarted && !_transferSessionOpen) {
        _transferSessionOpen = true;
        Future<void>(() async {
          await _router.push('/transfer-session');
          _transferSessionOpen = false;
        });
      }

      final pendingMessage = ref
          .read(appControllerProvider.notifier)
          .consumeNextPendingSystemMessage();
      if (pendingMessage != null) {
        final activeContext = _rootNavigatorKey.currentContext ?? context;
        final messenger = ScaffoldMessenger.maybeOf(activeContext);
        messenger?.showSnackBar(SnackBar(content: Text(pendingMessage)));
      }

      if (pairingChanged) {
        // Auto-cancel active pairing dialog on Device B if Device A cancelled/disconnected
        final activeIds = _activePairingDialogs.keys.toList();
        for (final id in activeIds) {
          final stillExists = next.pendingPairingRequests.any((r) => r.id == id);
          if (!stillExists) {
            final dialogState = _activePairingDialogs[id];
            if (dialogState != null && !dialogState.isPopped) {
              dialogState.isPopped = true;
              Navigator.of(
                dialogState.context,
              ).pop(false); // Dismiss the input dialog on Device B
              WidgetsBinding.instance.addPostFrameCallback((_) {
                final activeContext = _rootNavigatorKey.currentContext ?? context;
                final theme = Theme.of(activeContext);
                final colorScheme = theme.colorScheme;
                showDropNetDialog<void>(
                  context: activeContext,
                  builder: (context) => AlertDialog(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(32),
                    ),
                    backgroundColor: colorScheme.surface,
                    elevation: 6,
                    titlePadding: const EdgeInsets.fromLTRB(24, 28, 24, 16),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                    actionsPadding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
                    icon: Container(
                      width: 68,
                      height: 68,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [
                            colorScheme.errorContainer,
                            colorScheme.errorContainer.withValues(alpha: 0.5),
                          ],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: colorScheme.error.withValues(alpha: 0.15),
                            blurRadius: 16,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Icon(
                        Icons.warning_amber_rounded,
                        color: colorScheme.onErrorContainer,
                        size: 32,
                      ),
                    ),
                    title: Text(
                      'Pairing Cancelled',
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: colorScheme.onSurface,
                        letterSpacing: -0.5,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    content: Card(
                      elevation: 0,
                      color: colorScheme.surfaceContainerLow,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(24),
                        side: BorderSide(
                          color: colorScheme.outlineVariant.withValues(
                            alpha: 0.25,
                          ),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          'The pairing session was cancelled or disconnected by the other device.\n\nFor security, direct file transfers have been aborted. Please ensure both devices are open on the same local network and attempt to pair again.',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ),
                    actions: [
                      Row(
                        children: [
                          Expanded(
                            child: FilledButton.tonal(
                              onPressed: () => Navigator.of(context).pop(),
                              style: FilledButton.styleFrom(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(20),
                                ),
                                padding: const EdgeInsets.symmetric(vertical: 16),
                              ),
                              child: const Text(
                                'Close',
                                style: TextStyle(fontWeight: FontWeight.w700),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              });
            }
          }
        }
      }

      if (pairingChanged) {
        for (final request in next.pendingPairingRequests) {
          if (!_pairingDialogShownFor.contains(request.id)) {
            _pairingDialogShownFor.add(request.id);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _showIncomingPairingDialog(request);
            });
            break;
          }
        }
      }

      if (!identical(
        previous?.pendingManualConnectRequests,
        next.pendingManualConnectRequests,
      )) {
        for (final request in next.pendingManualConnectRequests) {
          if (!next.manualConnectEnabled) {
            unawaited(
              ref
                  .read(appControllerProvider.notifier)
                  .respondToIncomingManualConnectRequest(
                    request,
                    approved: false,
                  ),
            );
            continue;
          }
          if (!_manualConnectDialogShownFor.contains(request.id)) {
            _manualConnectDialogShownFor.add(request.id);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _showIncomingManualConnectDialog(request);
            });
            break;
          }
        }
      }

      if (!identical(
        previous?.pendingWebPeerRequests,
        next.pendingWebPeerRequests,
      )) {
        for (final peerRequest in next.pendingWebPeerRequests) {
          if (!_peerDialogShownFor.contains(peerRequest.id)) {
            _peerDialogShownFor.add(peerRequest.id);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _showWebPeerDialog(peerRequest);
            });
            break;
          }
        }
      }

      if (!identical(
        previous?.pendingRecipientCancellationNotices,
        next.pendingRecipientCancellationNotices,
      )) {
        for (final notice in next.pendingRecipientCancellationNotices) {
          if (!_cancellationNoticeShownFor.contains(notice.sessionId)) {
            _cancellationNoticeShownFor.add(notice.sessionId);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _showCancellationDialog(notice);
            });
            break;
          }
        }
      }

      if (!identical(
        previous?.pendingManualDisconnectNotices,
        next.pendingManualDisconnectNotices,
      )) {
        for (final notice in next.pendingManualDisconnectNotices) {
          if (!_manualDisconnectNoticeShownFor.contains(notice.id)) {
            _manualDisconnectNoticeShownFor.add(notice.id);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _showIncomingManualDisconnectDialog(notice);
            });
            break;
          }
        }
      }
    });
    if (!_startupRouteReady) {
      return DynamicColorBuilder(
        builder: (dynamicLight, dynamicDark) {
          final dynamicSeed = dynamicLight?.primary ?? dynamicDark?.primary;
          final effectiveSeed = themeSettings.useSystemAccent
              ? (dynamicSeed ?? Colors.indigo)
              : themeSettings.themeSeed;
          return MaterialApp(
            title: 'DropNet',
            debugShowCheckedModeBanner: false,
            themeMode: themeSettings.themeMode,
            theme: ThemeData(
              useMaterial3: true,
              brightness: Brightness.light,
              colorSchemeSeed: effectiveSeed,
            ),
            darkTheme: ThemeData(
              useMaterial3: true,
              brightness: Brightness.dark,
              colorSchemeSeed: effectiveSeed,
            ),
            home: const Scaffold(body: SizedBox.shrink()),
          );
        },
      );
    }
    return DynamicColorBuilder(
      builder: (dynamicLight, dynamicDark) {
        final dynamicSeed = dynamicLight?.primary ?? dynamicDark?.primary;
        final effectiveSeed = themeSettings.useSystemAccent
            ? (dynamicSeed ?? Colors.indigo)
            : themeSettings.themeSeed;
        return MaterialApp.router(
          title: 'DropNet',
          debugShowCheckedModeBanner: false,
          routerConfig: _router,
          builder: (context, child) {
            final appChild = child ?? const SizedBox.shrink();
            if (!_supportsGlobalDrop) {
              return appChild;
            }
            return DropTarget(
              onDragEntered: (_) => _setGlobalDragActive(true),
              onDragExited: (_) => _setGlobalDragActive(false),
              onDragDone: _handleGlobalDrop,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  appChild,
                  if (_globalDragActive) _buildGlobalDropOverlay(context),
                ],
              ),
            );
          },
          themeMode: themeSettings.themeMode,
          theme: ThemeData(
            useMaterial3: true,
            brightness: Brightness.light,
            colorSchemeSeed: effectiveSeed,
            pageTransitionsTheme: const PageTransitionsTheme(
              builders: {
                TargetPlatform.android: ZoomPageTransitionsBuilder(),
                TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
                TargetPlatform.windows: FadeUpwardsPageTransitionsBuilder(),
                TargetPlatform.macOS: FadeUpwardsPageTransitionsBuilder(),
                TargetPlatform.linux: FadeUpwardsPageTransitionsBuilder(),
              },
            ),
            cardTheme: CardThemeData(
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
            ),
          ),
          darkTheme: ThemeData(
            useMaterial3: true,
            brightness: Brightness.dark,
            colorSchemeSeed: effectiveSeed,
            pageTransitionsTheme: const PageTransitionsTheme(
              builders: {
                TargetPlatform.android: ZoomPageTransitionsBuilder(),
                TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
                TargetPlatform.windows: FadeUpwardsPageTransitionsBuilder(),
                TargetPlatform.macOS: FadeUpwardsPageTransitionsBuilder(),
                TargetPlatform.linux: FadeUpwardsPageTransitionsBuilder(),
              },
            ),
            cardTheme: CardThemeData(
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
            ),
          ),
        );
      },
    );
  }

  bool get _supportsGlobalDrop {
    if (kIsWeb) {
      return true;
    }
    return switch (defaultTargetPlatform) {
      TargetPlatform.android ||
      TargetPlatform.windows ||
      TargetPlatform.linux ||
      TargetPlatform.macOS => true,
      _ => false,
    };
  }

  Future<bool> _hasRequiredAndroidStorageAccess() async {
    final manage = await Permission.manageExternalStorage.status;
    if (manage.isGranted) {
      return true;
    }

    final storage = await Permission.storage.status;
    return storage.isGranted;
  }

  Future<void> _routeForStartup() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final seen = prefs.getBool('onboarding.completed') ?? false;
      if (!seen) {
        _router.go('/welcome');
        return;
      }

      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        final ok = await _hasRequiredAndroidStorageAccess();
        _router.go(ok ? '/receive' : '/permission');
        return;
      }

      _router.go('/receive');
    } catch (_) {
      _router.go('/welcome');
    }
  }

  void _setGlobalDragActive(bool value) {
    if (!mounted || _globalDragActive == value) {
      return;
    }
    setState(() => _globalDragActive = value);
  }

  void _handleGlobalDrop(DropDoneDetails detail) {
    _setGlobalDragActive(false);

    final dropped = detail.files
        .map((file) => file.path.trim())
        .where((path) => path.isNotEmpty)
        .toList(growable: false);
    if (dropped.isEmpty) {
      return;
    }

    ref.read(appControllerProvider.notifier).addPendingSharedFiles(dropped);

    if (!_isSendRouteVisible()) {
      _router.go('/send');
    }
  }

  Future<void> _showIncomingPairingDialog(
    IncomingPairingRequest request,
  ) async {
    final dialogContext = _rootNavigatorKey.currentContext;
    if (!mounted || dialogContext == null) {
      _pairingDialogShownFor.remove(request.id);
      return;
    }

    final dialogState = _ActivePairingDialog(context: dialogContext);
    _activePairingDialogs[request.id] = dialogState;

    final approved = await showInstantDialog<bool>(
      context: dialogContext,
      builder: (context) {
        dialogState.context = context;
        return PairingCodeDialog(
          deviceName: request.fromDeviceName,
          fileName: 'Pairing Request',
          expectedCode: request.pairingCode,
        );
      },
    );

    dialogState.isPopped = true;
    _activePairingDialogs.remove(request.id);

    if (!mounted) {
      return;
    }

    await ref
        .read(appControllerProvider.notifier)
        .respondToIncomingPairingRequest(request, approved: approved == true);

    if (!mounted) {
      return;
    }

    final activeContext = _rootNavigatorKey.currentContext;
    if (activeContext == null || !activeContext.mounted) {
      return;
    }

    final messenger = ScaffoldMessenger.maybeOf(activeContext);
    if (approved == true) {
      messenger?.showSnackBar(
        SnackBar(
          content: Text('${request.fromDeviceName} paired successfully.'),
        ),
      );
    } else {
      messenger?.showSnackBar(
        const SnackBar(
          content: Text('Pairing verification failed or canceled.'),
        ),
      );
    }
  }

  Future<void> _showIncomingManualConnectDialog(
    IncomingManualConnectRequest request,
  ) async {
    final dialogContext = _rootNavigatorKey.currentContext;
    if (!mounted || dialogContext == null) {
      _manualConnectDialogShownFor.remove(request.id);
      return;
    }

    final theme = Theme.of(dialogContext);
    final colorScheme = theme.colorScheme;

    final approved = await showDropNetDialog<bool>(
      context: dialogContext,
      builder: (context) {
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(32),
          ),
          backgroundColor: colorScheme.surface,
          elevation: 6,
          titlePadding: const EdgeInsets.fromLTRB(24, 28, 24, 16),
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          actionsPadding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
          icon: Container(
            width: 68,
            height: 68,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  colorScheme.primaryContainer,
                  colorScheme.primaryContainer.withValues(alpha: 0.5),
                ],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: colorScheme.primary.withValues(alpha: 0.15),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Icon(
              Icons.lan_rounded,
              color: colorScheme.onPrimaryContainer,
              size: 32,
            ),
          ),
          title: Text(
            'Connection Request',
            style: theme.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.w800,
              color: colorScheme.onSurface,
              letterSpacing: -0.5,
            ),
            textAlign: TextAlign.center,
          ),
          content: SizedBox(
            width: 320,
            child: Card(
              elevation: 0,
              color: colorScheme.surfaceContainerLow,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
                side: BorderSide(
                  color: colorScheme.outlineVariant.withValues(
                    alpha: 0.25,
                  ),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Text(
                  '${request.fromDeviceName} (${request.fromDevicePlatform.toUpperCase()}) wants to connect manually with this device.\n\nDo you want to accept?',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ),
            ),
          ),
          actions: [
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(false),
                    style: OutlinedButton.styleFrom(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                    ),
                    child: const Text(
                      'Reject',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(true),
                    style: FilledButton.styleFrom(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                    ),
                    child: const Text(
                      'Accept',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );

    if (!mounted) {
      return;
    }

    await ref
        .read(appControllerProvider.notifier)
        .respondToIncomingManualConnectRequest(request, approved: approved == true);
  }

  bool _isSendRouteVisible() {
    final path = _router.routeInformationProvider.value.uri.path;
    final hasPushedRoute = _rootNavigatorKey.currentState?.canPop() ?? false;
    return path.startsWith('/send') && !hasPushedRoute;
  }

  Widget _buildGlobalDropOverlay(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return IgnorePointer(
      child: Container(
        color: colorScheme.primary.withValues(alpha: 0.08),
        child: Center(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 420),
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            decoration: BoxDecoration(
              color: colorScheme.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: colorScheme.outlineVariant),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.file_upload_rounded),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    'Drop files anywhere to share with DropNet',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showCancellationDialog(RecipientCancellationNotice notice) async {
    final dialogContext = _rootNavigatorKey.currentContext;
    if (!mounted || dialogContext == null) {
      _cancellationNoticeShownFor.remove(notice.sessionId);
      return;
    }
    
    final theme = Theme.of(dialogContext);
    final colorScheme = theme.colorScheme;
    
    await showDropNetDialog<void>(
      context: dialogContext,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(32),
        ),
        backgroundColor: colorScheme.surface,
        elevation: 6,
        titlePadding: const EdgeInsets.fromLTRB(24, 28, 24, 16),
        contentPadding: const EdgeInsets.symmetric(horizontal: 24),
        actionsPadding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
        icon: Container(
          width: 68,
          height: 68,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [
                colorScheme.errorContainer,
                colorScheme.errorContainer.withValues(alpha: 0.5),
              ],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: colorScheme.error.withValues(alpha: 0.15),
                blurRadius: 16,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Icon(
            Icons.cancel_outlined,
            color: colorScheme.onErrorContainer,
            size: 32,
          ),
        ),
        title: Text(
          'Transfer Cancelled',
          style: theme.textTheme.headlineSmall?.copyWith(
            fontWeight: FontWeight.w800,
            color: colorScheme.onSurface,
            letterSpacing: -0.5,
          ),
          textAlign: TextAlign.center,
        ),
        content: Card(
          elevation: 0,
          color: colorScheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: BorderSide(
              color: colorScheme.outlineVariant.withValues(
                alpha: 0.25,
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Text(
              'The transfer session was cancelled by the Recipient (${notice.deviceName}).\n\nAny partially sent files have been rejected and cleaned up.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ),
        ),
        actions: [
          Row(
            children: [
              Expanded(
                child: FilledButton.tonal(
                  onPressed: () => Navigator.of(context).pop(),
                  style: FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 16),
                  ),
                  child: const Text(
                    'Close',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
    
    if (mounted) {
      ref.read(appControllerProvider.notifier).dismissRecipientCancellationNotice(notice.sessionId);
    }
  }

  Future<void> _showIncomingManualDisconnectDialog(
    RemoteManualDisconnectNotice notice,
  ) async {
    final dialogContext = _rootNavigatorKey.currentContext;
    if (!mounted || dialogContext == null) {
      _manualDisconnectNoticeShownFor.remove(notice.id);
      return;
    }

    final theme = Theme.of(dialogContext);
    final colorScheme = theme.colorScheme;

    await showDropNetDialog<void>(
      context: dialogContext,
      builder: (context) {
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(32),
          ),
          backgroundColor: colorScheme.surface,
          elevation: 6,
          titlePadding: const EdgeInsets.fromLTRB(24, 28, 24, 16),
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          actionsPadding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
          icon: Container(
            width: 68,
            height: 68,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  colorScheme.errorContainer,
                  colorScheme.errorContainer.withValues(alpha: 0.5),
                ],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: colorScheme.error.withValues(alpha: 0.15),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Icon(
              Icons.link_off_rounded,
              color: colorScheme.onErrorContainer,
              size: 32,
            ),
          ),
          title: Text(
            'Device disconnected',
            style: theme.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.w800,
              color: colorScheme.onSurface,
              letterSpacing: -0.5,
            ),
            textAlign: TextAlign.center,
          ),
          content: Card(
            elevation: 0,
            color: colorScheme.surfaceContainerLow,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
              side: BorderSide(
                color: colorScheme.outlineVariant.withValues(
                  alpha: 0.25,
                ),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Text(
                '${notice.fromDeviceName} disconnected the manual connection.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ),
          ),
          actions: [
            Row(
              children: [
                Expanded(
                  child: FilledButton.tonal(
                    onPressed: () => Navigator.of(context).pop(),
                    style: FilledButton.styleFrom(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(20),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                    ),
                    child: const Text(
                      'Close',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );

    if (mounted) {
      ref.read(appControllerProvider.notifier).dismissManualDisconnectNotice(notice.id);
    }
  }

  /// Shown while Android copies shared content into the app (large files
  /// from apps like WhatsApp). Closes itself once the import finishes.
  void _showSharedImportDialog() {
    // Only when preparing actually takes a moment: most shares (including
    // large files that can be read in place) finish almost instantly, and a
    // popup that flashes for a few milliseconds is just noise.
    if (_sharedImportDialogDelay?.isActive ?? false) {
      return;
    }
    _sharedImportDialogDelay = Timer(const Duration(milliseconds: 250), () {
      if (mounted && ref.read(appControllerProvider).sharedImportInProgress) {
        _presentSharedImportDialog();
        WidgetsBinding.instance.scheduleFrame();
      }
    });
  }

  void _presentSharedImportDialog() {
    // After the frame, so the switch to the Send tab triggered by the same
    // state change happens first and can't dismiss this popup.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _sharedImportDialogContext != null) {
        return;
      }
      if (!ref.read(appControllerProvider).sharedImportInProgress) {
        return;
      }
      final dialogContext = _rootNavigatorKey.currentContext;
      if (dialogContext == null) {
        // Navigator not built yet (app still starting): try next frame.
        _presentSharedImportDialog();
        WidgetsBinding.instance.scheduleFrame();
        return;
      }
      unawaited(
        showDropNetDialog<void>(
          context: dialogContext,
          barrierLabel: 'Preparing shared files',
          builder: (context) {
            _sharedImportDialogContext = context;
            // The import may have finished while the popup was opening.
            if (!ref.read(appControllerProvider).sharedImportInProgress) {
              _closeSharedImportDialog();
            }
            final colorScheme = Theme.of(context).colorScheme;
            return AlertDialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(32),
              ),
              backgroundColor: colorScheme.surface,
              elevation: 6,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const ExpressiveLoader(),
                  const SizedBox(height: 16),
                  Text(
                    'Preparing shared files…',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyLarge,
                  ),
                ],
              ),
            );
          },
        ).whenComplete(() {
          _sharedImportDialogContext = null;
          // Removed while the import is still running — typically because
          // switching to the Send tab replaced a page (Settings, History…)
          // the popup was stacked on. Put it back so the user isn't left
          // without any sign that the file is still being prepared.
          if (mounted &&
              ref.read(appControllerProvider).sharedImportInProgress) {
            _presentSharedImportDialog();
          }
        }),
      );
    });
  }

  void _closeSharedImportDialog() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final dialogContext = _sharedImportDialogContext;
      _sharedImportDialogContext = null;
      if (dialogContext == null || !dialogContext.mounted) {
        return;
      }
      final route = ModalRoute.of(dialogContext);
      if (route != null && route.isActive) {
        Navigator.of(dialogContext).removeRoute(route);
      }
    });
  }

  void _reconcileIncomingRequests(AppState next) {
    // 1) Process Quick Save auto-approvals deterministically first so they
    // never flash or queue behind a modal dialog.
    for (final req in next.pendingIncomingRequests) {
      if (IncomingTransferRequestLogic.shouldAutoApproveAppRequest(next, req)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            ref
                .read(appControllerProvider.notifier)
                .approveIncomingRequest(req.id);
          }
        });
      }
    }

    // 2) If an active modal is currently displayed, dismiss it cleanly if its
    // underlying request was expired, cancelled, or switched to list-only mode.
    final activeKey = _activeIncomingModalKey;
    final activeContext = _activeIncomingModalContext;
    if (activeKey == null || activeContext == null) {
      return;
    }

    final stillPending = activeKey.startsWith('app:')
        ? next.pendingIncomingRequests.any(
            (r) => 'app:${r.id}' == activeKey,
          )
        : next.pendingWebIncomingUploads.any(
            (r) => 'web:${r.id}' == activeKey,
          );
    final suppressedByList = next.showIncomingRequestList;

    if (stillPending && !suppressedByList) {
      return;
    }

    final expiredSender = _activeIncomingSenderName;
    _activeIncomingModalKey = null;
    _activeIncomingModalContext = null;
    _activeIncomingSenderName = null;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !activeContext.mounted) return;
      final route = ModalRoute.of(activeContext);
      if (route != null && route.isActive) {
        Navigator.of(activeContext).removeRoute(route);
        if (!stillPending && expiredSender != null) {
          final messengerContext = _rootNavigatorKey.currentContext;
          if (messengerContext != null) {
            ScaffoldMessenger.maybeOf(messengerContext)?.showSnackBar(
              SnackBar(
                content: Text(
                  'Transfer request from $expiredSender expired or was withdrawn.',
                ),
              ),
            );
          }
        }
      }
    });
  }

  void _scheduleIncomingModalPump({bool delayed = false}) {
    if (!mounted) return;
    if (delayed) {
      _incomingRetryTimer?.cancel();
      _incomingRetryTimer = Timer(const Duration(milliseconds: 160), () {
        _incomingRetryTimer = null;
        if (mounted) _scheduleIncomingModalPump();
      });
      return;
    }
    if (_incomingPumpScheduled) return;
    _incomingPumpScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _incomingPumpScheduled = false;
      _pumpIncomingRequestModal();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _pumpIncomingRequestModal() async {
    if (!mounted || _activeIncomingModalKey != null) {
      return;
    }

    final appState = ref.read(appControllerProvider);
    if (appState.showIncomingRequestList) {
      _incomingRetryTimer?.cancel();
      return;
    }

    final queue = IncomingTransferRequestLogic.buildUnifiedQueue(appState)
        .where(
          (entry) =>
              entry.appRequest == null ||
              !IncomingTransferRequestLogic.shouldAutoApproveAppRequest(
                appState,
                entry.appRequest!,
              ),
        )
        .toList(growable: false);

    if (queue.isEmpty) {
      _incomingRetryTimer?.cancel();
      return;
    }

    final dialogContext = _rootNavigatorKey.currentContext;
    if (!_startupRouteReady ||
        dialogContext == null ||
        !dialogContext.mounted) {
      // Root navigator isn't mounted yet (startup/permission check/navigation):
      // retry shortly so incoming requests arriving early never silently drop.
      _scheduleIncomingModalPump(delayed: true);
      return;
    }

    await _showUnifiedIncomingTransferDialog(dialogContext, queue.first);
  }

  Future<void> _showUnifiedIncomingTransferDialog(
    BuildContext dialogContext,
    IncomingRequestQueueEntry entry,
  ) async {
    final viewData = entry.viewData;
    final keyId = viewData.keyId;
    _activeIncomingModalKey = keyId;
    _activeIncomingSenderName = viewData.senderName;

    bool? approved;
    try {
      approved = await showInstantDialog<bool>(
        context: dialogContext,
        useSafeArea: false,
        builder: (context) {
          _activeIncomingModalContext = context;
          return PopScope(
            canPop: false,
            child: _IncomingRequestModalHost(
              viewData: viewData,
              timeoutSeconds:
                  ref.read(appControllerProvider).incomingRequestTimeoutSeconds,
              onAccept: () => Navigator.of(context).pop(true),
              onReject: () => Navigator.of(context).pop(false),
              onTimeoutExpired: () {
                if (Navigator.of(context).canPop()) {
                  Navigator.of(context).pop(false);
                }
              },
            ),
          );
        },
      );
    } finally {
      if (_activeIncomingModalKey == keyId) {
        _activeIncomingModalKey = null;
        _activeIncomingModalContext = null;
        _activeIncomingSenderName = null;
      }
    }

    if (!mounted) return;

    // null means the route was closed without an explicit user decision (e.g.
    // a navigation push/go replaced the route beneath it, or _reconcile cleared
    // it). Re-pump: if still pending, it re-appears cleanly.
    if (approved == null) {
      _scheduleIncomingModalPump(delayed: true);
      return;
    }

    final controller = ref.read(appControllerProvider.notifier);
    if (entry.webRequest != null) {
      if (approved) {
        controller.approveWebIncomingUpload(entry.webRequest!.id);
      } else {
        controller.rejectWebIncomingUpload(entry.webRequest!.id);
      }
      _scheduleIncomingModalPump();
      return;
    }

    final appReq = entry.appRequest;
    if (appReq == null) {
      _scheduleIncomingModalPump();
      return;
    }

    if (!approved) {
      controller.rejectIncomingRequest(appReq.id);
      _scheduleIncomingModalPump();
      return;
    }

    if (viewData.requiresVerification) {
      final verificationContext = _rootNavigatorKey.currentContext;
      if (verificationContext == null || !verificationContext.mounted) {
        _scheduleIncomingModalPump(delayed: true);
        return;
      }
      final codeApproved = await showInstantDialog<bool>(
        context: verificationContext,
        builder: (context) => PairingCodeDialog(
          deviceName: appReq.fromDeviceName,
          fileName: appReq.fileName,
          expectedCode: appReq.pairingCode,
        ),
      );
      if (!mounted) return;
      if (codeApproved == null) {
        _scheduleIncomingModalPump(delayed: true);
        return;
      }
      if (codeApproved) {
        controller.approveIncomingRequest(appReq.id);
      } else {
        controller.rejectIncomingRequest(appReq.id);
      }
    } else {
      controller.approveIncomingRequest(appReq.id);
    }

    _scheduleIncomingModalPump();
  }

  Future<void> _showWebPeerDialog(WebPeerConnectRequest request) async {
    final dialogContext = _rootNavigatorKey.currentContext;
    if (!mounted || dialogContext == null) {
      _scheduleWebPeerDialogRetry(request.id);
      return;
    }
    final theme = Theme.of(dialogContext);
    final colorScheme = theme.colorScheme;

    final approved = await showDropNetDialog<bool>(
      context: dialogContext,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        backgroundColor: colorScheme.surface,
        surfaceTintColor: Colors.transparent,
        titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 12),
        contentPadding: const EdgeInsets.symmetric(horizontal: 24),
        actionsPadding: const EdgeInsets.fromLTRB(24, 16, 24, 22),
        icon: Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: colorScheme.secondaryContainer,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Icon(
            Icons.language_rounded,
            color: colorScheme.onSecondaryContainer,
            size: 28,
          ),
        ),
        title: Text(
          'Allow browser connection?',
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w800,
            color: colorScheme.onSurface,
          ),
          textAlign: TextAlign.center,
        ),
        content: Container(
          width: 340,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: colorScheme.outlineVariant.withValues(alpha: 0.4),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                request.name,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'IP: ${request.ip}  •  HTTPS Web Portal',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                'Granting access lets this browser send and receive files during the active Web Portal session.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
        actions: [
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  style: OutlinedButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  child: const Text(
                    'Reject',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  style: FilledButton.styleFrom(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  child: const Text(
                    'Connect',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (approved == null) {
      _scheduleWebPeerDialogRetry(request.id);
      return;
    }
    if (approved == true) {
      ref.read(appControllerProvider.notifier).approveWebPeerRequest(request.id);
    } else {
      ref.read(appControllerProvider.notifier).rejectWebPeerRequest(request.id);
    }
  }

  void _scheduleWebPeerDialogRetry(String requestId) {
    _peerDialogShownFor.remove(requestId);

    Future<void>.delayed(const Duration(milliseconds: 220), () {
      if (!mounted) return;

      WebPeerConnectRequest? pendingRequest;
      for (final item
          in ref.read(appControllerProvider).pendingWebPeerRequests) {
        if (item.id == requestId) {
          pendingRequest = item;
          break;
        }
      }

      if (pendingRequest == null || _peerDialogShownFor.contains(requestId)) {
        return;
      }

      _peerDialogShownFor.add(requestId);
      _showWebPeerDialog(pendingRequest);
    });
  }
}

class _IncomingRequestModalHost extends StatefulWidget {
  const _IncomingRequestModalHost({
    required this.viewData,
    required this.timeoutSeconds,
    required this.onAccept,
    required this.onReject,
    required this.onTimeoutExpired,
  });

  final IncomingTransferRequestViewData viewData;
  final int timeoutSeconds;
  final VoidCallback onAccept;
  final VoidCallback onReject;
  final VoidCallback onTimeoutExpired;

  @override
  State<_IncomingRequestModalHost> createState() =>
      _IncomingRequestModalHostState();
}

class _IncomingRequestModalHostState extends State<_IncomingRequestModalHost> {
  Timer? _timer;
  int? _remainingSeconds;
  bool _expiredFired = false;

  @override
  void initState() {
    super.initState();
    _syncCountdown();
    if (widget.viewData.supportsCountdownTimeout) {
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        _syncCountdown();
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _syncCountdown() {
    final rem = IncomingTransferRequestLogic.remainingTime(
      widget.viewData,
      widget.timeoutSeconds,
    );
    if (rem == null) return;
    final seconds = rem.inSeconds.clamp(0, widget.timeoutSeconds);
    if (mounted) {
      setState(() => _remainingSeconds = seconds);
    }
    if (rem.isNegative && !_expiredFired) {
      _expiredFired = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onTimeoutExpired();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final isDesktop = width >= IncomingTransferRequestView.desktopBreakpoint;
    final child = IncomingTransferRequestView(
      data: widget.viewData,
      remainingSeconds: _remainingSeconds,
      totalTimeoutSeconds: widget.viewData.supportsCountdownTimeout
          ? widget.timeoutSeconds
          : null,
      onAccept: widget.onAccept,
      onReject: widget.onReject,
    );
    if (isDesktop) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: child,
      );
    }
    return child;
  }
}

class _DropNetLifecycleObserver extends WidgetsBindingObserver {
  _DropNetLifecycleObserver({required this.onDetached, required this.onResume});

  final Future<void> Function() onDetached;
  final VoidCallback onResume;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      onDetached();
    } else if (state == AppLifecycleState.resumed) {
      onResume();
    }
  }
}

class _ActivePairingDialog {
  _ActivePairingDialog({required this.context});
  BuildContext context;
  bool isPopped = false;
}
