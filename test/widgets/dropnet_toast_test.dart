import 'package:dropnet/widgets/dropnet_toast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'DropNetToast renders floating toast adapted to active ColorScheme and auto-dismisses',
    (tester) async {
      final seedScheme = ColorScheme.fromSeed(
        seedColor: Colors.teal,
        brightness: Brightness.dark,
      );

      late BuildContext capturedContext;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            useMaterial3: true,
            colorScheme: seedScheme,
            snackBarTheme: DropNetToast.snackBarTheme(seedScheme),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                capturedContext = context;
                return const Center(child: Text('Home'));
              },
            ),
          ),
        ),
      );

      DropNetToast.success(
        capturedContext,
        'Link copied to clipboard.',
        duration: const Duration(milliseconds: 300),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Link copied to clipboard.'), findsOneWidget);
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);

      // Verify replacement works cleanly without stacking
      DropNetToast.warning(
        capturedContext,
        'File has been moved or is no longer available.',
        duration: const Duration(milliseconds: 300),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Link copied to clipboard.'), findsNothing);
      expect(
        find.text('File has been moved or is no longer available.'),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);

      // Let auto-dismiss timer + reverse animation finish
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(
        find.text('File has been moved or is no longer available.'),
        findsNothing,
      );
    },
  );
}
