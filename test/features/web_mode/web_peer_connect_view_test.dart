import 'package:dropnet/core/networking/web_server_service.dart';
import 'package:dropnet/features/web_mode/widgets/web_peer_connect_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('WebPeerConnectView responsive layout', () {
    final request = WebPeerConnectRequest(
      id: 'web-req-1',
      name: 'Chrome on macOS',
      ip: '192.168.1.88',
      requestedAt: DateTime(2026, 12, 15, 2, 0),
    );

    testWidgets('renders full-screen Scaffold on mobile and popup card on desktop without overflow', (tester) async {
      var accepted = 0;
      var rejected = 0;

      // Mobile (< 720): full-screen Scaffold
      await tester.binding.setSurfaceSize(const Size(412, 892));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.indigo),
          home: WebPeerConnectView(
            request: request,
            onAccept: () => accepted++,
            onReject: () => rejected++,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Scaffold), findsOneWidget);
      expect(find.text('Allow browser connection?'), findsOneWidget);
      expect(find.text('Chrome on macOS'), findsNWidgets(2));
      expect(find.text('192.168.1.88'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Connect'));
      expect(accepted, 1);

      // Desktop (>= 720): popup-like Material surface (no Scaffold)
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.indigo),
          home: WebPeerConnectView(
            request: request,
            onAccept: () => accepted++,
            onReject: () => rejected++,
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(Scaffold), findsNothing);
      expect(find.text('Allow browser connection?'), findsOneWidget);
      expect(find.text('Local network HTTPS browser session'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Reject'));
      expect(rejected, 1);

      await tester.binding.setSurfaceSize(null);
    });
  });
}
