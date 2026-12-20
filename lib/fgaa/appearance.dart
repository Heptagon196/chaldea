import 'package:material_ui/material_ui.dart';

class HostAppearance {
  final bool dark;
  final bool mobile;
  final bool hostNavigation;
  final Color accent, background, surface;
  const HostAppearance(
    this.dark,
    this.accent,
    this.background,
    this.surface, {
    this.mobile = false,
    this.hostNavigation = false,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HostAppearance &&
          dark == other.dark &&
          mobile == other.mobile &&
          hostNavigation == other.hostNavigation &&
          accent == other.accent &&
          background == other.background &&
          surface == other.surface;

  @override
  int get hashCode => Object.hash(dark, mobile, hostNavigation, accent, background, surface);

  factory HostAppearance.fromJson(Map<String, dynamic> value) {
    Color color(String key) {
      final text = value[key];
      if (text is! String || !RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(text)) throw const FormatException();
      return Color(0xff000000 | int.parse(text.substring(1), radix: 16));
    }

    if (value['dark'] is! bool) throw const FormatException();
    return HostAppearance(
      value['dark'],
      color('accent'),
      color('background'),
      color('surface'),
      mobile: value['mobile'] == true,
      hostNavigation: value['hostNavigation'] == true,
    );
  }
  ThemeData apply(ThemeData base) {
    final fg = dark ? const Color(0xFFF1F3F6) : const Color(0xFF1B2532);
    final border = dark ? const Color(0xFF2E3440) : const Color(0xFFE5E7EB);
    return base.copyWith(
      colorScheme: ColorScheme.fromSeed(
        seedColor: accent,
        brightness: dark ? Brightness.dark : Brightness.light,
        primary: accent,
        surface: surface,
      ),
      scaffoldBackgroundColor: background,
      tooltipTheme: (mobile || hostNavigation)
          ? base.tooltipTheme.copyWith(triggerMode: TooltipTriggerMode.manual)
          : base.tooltipTheme,
      appBarTheme: hostNavigation
          ? base.appBarTheme.copyWith(
              toolbarHeight: 52,
              backgroundColor: surface,
              foregroundColor: fg,
              elevation: 0,
              scrolledUnderElevation: 0,
              surfaceTintColor: Colors.transparent,
              iconTheme: IconThemeData(color: fg, size: 22),
              actionsIconTheme: IconThemeData(color: fg, size: 22),
              titleTextStyle: TextStyle(color: fg, fontSize: 16, fontWeight: FontWeight.w600),
              shape: Border(bottom: BorderSide(color: border, width: 1)),
            )
          : base.appBarTheme,
    );
  }
}

final hostAppearance = ValueNotifier<HostAppearance?>(null);
final hostRequestedRoute = ValueNotifier<String?>(null);
void Function(String route)? hostReportRoute;
void Function(String phase, {double? progress, String detail, bool? mirror})? hostReportDataState;
void Function(String action, {bool? mirror})? hostDataActionHandler;
void Function()? hostOpenDrawer;
bool Function(BuildContext context)? hostIsCatalogRoot;
