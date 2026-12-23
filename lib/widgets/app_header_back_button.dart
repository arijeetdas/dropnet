import 'package:material_ui/material_ui.dart';

/// Circular Material 3 Expressive back button for `AppBar` and `SliverAppBar`
/// `leading` slots.
///
/// `SliverAppBar.medium` / `large` assign tight rectangular constraints
/// (`56 x 64`) to their `leading` child. Wrapping a square `IconButton` inside
/// [Center] prevents the button from stretching into a vertical oval on mobile
/// or desktop.
class AppHeaderBackButton extends StatelessWidget {
  const AppHeaderBackButton({
    super.key,
    this.onPressed,
    this.usePrimaryContainer = false,
    this.tooltip = 'Back',
  });

  final VoidCallback? onPressed;
  final bool usePrimaryContainer;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final handler = onPressed ?? () => Navigator.of(context).maybePop();
    final shapeStyle = IconButton.styleFrom(
      shape: const CircleBorder(),
      padding: EdgeInsets.zero,
      fixedSize: const Size.square(40),
      minimumSize: const Size.square(40),
      maximumSize: const Size.square(40),
      backgroundColor:
          usePrimaryContainer ? colorScheme.primaryContainer : null,
      foregroundColor:
          usePrimaryContainer ? colorScheme.onPrimaryContainer : null,
    );

    return Center(
      child: SizedBox.square(
        dimension: 40,
        child: usePrimaryContainer
            ? IconButton.filled(
                tooltip: tooltip,
                style: shapeStyle,
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: handler,
              )
            : IconButton.filledTonal(
                tooltip: tooltip,
                style: shapeStyle,
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: handler,
              ),
      ),
    );
  }
}
