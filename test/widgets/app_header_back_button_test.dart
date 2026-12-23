import 'package:dropnet/widgets/app_header_back_button.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'AppHeaderBackButton renders as a perfect 40x40 circle inside SliverAppBar.medium and AppBar',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                SliverAppBar.medium(
                  title: const Text('Settings'),
                  leading: const AppHeaderBackButton(usePrimaryContainer: true),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final sliverBtnSize = tester.getSize(find.byType(IconButton));
      expect(sliverBtnSize.width, 40.0);
      expect(sliverBtnSize.height, 40.0);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(
              title: const Text('Details'),
              leading: const AppHeaderBackButton(),
            ),
            body: const SizedBox.shrink(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final appBarBtnSize = tester.getSize(find.byType(IconButton));
      expect(appBarBtnSize.width, 40.0);
      expect(appBarBtnSize.height, 40.0);
    },
  );
}
