part of 'split_route.dart';

/// BackButton used on master page which will pop all top detail routes
/// if [onPressed] is omitted.
/// When embedded with FGAA hostNavigation, catalog root pages show a Menu (≡)
/// button that opens FGAA's unified global sidebar instead of a dead back arrow.
class MasterBackButton extends StatelessWidget {
  final Color? color;
  final VoidCallback? onPressed;

  const MasterBackButton({super.key, this.color, this.onPressed});

  @override
  Widget build(BuildContext context) {
    if (onPressed == null &&
        hostAppearance.value?.hostNavigation == true &&
        hostOpenDrawer != null &&
        (hostIsCatalogRoot?.call(context) ?? !Navigator.canPop(context))) {
      return IconButton(
        icon: const Icon(Icons.menu),
        color: color,
        tooltip: MaterialLocalizations.of(context).openAppDrawerTooltip,
        onPressed: () => hostOpenDrawer?.call(),
      );
    }
    return BackButton(
      color: color,
      onPressed: () {
        if (SplitRoute.of(context)?.detail == false) {
          SplitRoute.popDetailRoutes(context);
        }
        if (onPressed != null) {
          onPressed!();
        } else {
          Navigator.maybePop(context);
        }
      },
    );
  }
}
