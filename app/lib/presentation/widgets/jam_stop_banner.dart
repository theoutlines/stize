import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/map_support.dart';
import '../../domain/models/route_alert.dart';
import '../../domain/models/vehicle_type.dart';
import '../../l10n/app_localizations.dart';
import '../providers/providers.dart';
import '../../core/design/stize_icons.dart';
import '../../core/design/stize_tokens.dart';
import 'notice_strip.dart';

/// The soft delay banner shown on a stop board that is *downstream* of a detected
/// tram or trolleybus jam, plus the neutral bus-substitution notice. Tone is deliberately an
/// observation ("stopped longer than usual — possible delay"), never a claim of a
/// breakdown. Inert unless `jam_detection_show` is on and the feed is healthy.
class JamStopBanner extends ConsumerWidget {
  const JamStopBanner({super.key, required this.stopId, required this.lines});

  final String stopId;

  /// Lines this stop serves — used to match substitution notices to the stop.
  final List<String> lines;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(jamDetectionEnabledProvider)) return const SizedBox.shrink();
    final board = ref.watch(jamsProvider).valueOrNull;
    if (board == null || !board.feedHealthy) return const SizedBox.shrink();

    final l10n = AppLocalizations.of(context);
    final alerts =
        ref.watch(alertsProvider).valueOrNull ?? const <RouteAlert>[];

    final widgets = <Widget>[];

    // Delay banner: this stop is within/ahead of a jam on a line it serves.
    final jam = board.affectedJamAt(stopId);
    if (jam != null) {
      // 7b — official confirmation: if an active route alert already names this
      // line, that's the *cause* (bgprevoz). Show the alert's own text (its tone),
      // not our inference. Without an alert, our signal stays an observation.
      final alert = alerts
          .where(
            (a) => !a.isExpired && a.isActiveNow && a.matchesLine(jam.line),
          )
          .cast<RouteAlert?>()
          .firstWhere((a) => true, orElse: () => null);
      final locale = Localizations.localeOf(context).languageCode;
      widgets.add(
        _banner(
          context,
          icon: StizeIcons.hourglass,
          text: alert != null
              ? alert.localizedSummary(locale)
              : lineTypeOf(jam.line) == VehicleType.trolleybus
              ? l10n.jamStopBannerTitleTrolleybus(jam.line)
              : l10n.jamStopBannerTitle(jam.line),
          official: alert != null,
        ),
      );
    }

    // Substitution notice: a bus is running one of this stop's tram lines. If a
    // route alert already announced it, it's planned — keep the same neutral tone
    // (no extra loudness), so this notice is purely informational either way.
    final servedSubs = board.substitutions
        .where((s) => lines.any((l) => l.toLowerCase() == s.line.toLowerCase()))
        .map((s) => s.line)
        .toSet();
    for (final line in servedSubs) {
      // Skip if we already surface it via a route alert to avoid double-telling.
      final announced = alerts.any((a) => !a.isExpired && a.matchesLine(line));
      if (announced) continue;
      widgets.add(
        _banner(
          context,
          icon: StizeIcons.bus,
          text: lineTypeOf(line) == VehicleType.trolleybus
              ? l10n.jamSubstitutionNoticeTrolleybus(line)
              : l10n.jamSubstitutionNotice(line),
        ),
      );
    }

    if (widgets.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: widgets,
    );
  }

  Widget _banner(
    BuildContext context, {
    required IconData icon,
    required String text,
    bool official = false,
  }) {
    // DS Banner, jam: `jam` at 13%, 20% when the city confirmed it. A flat
    // NoticeStrip that opens the board's list, like the Nearby jam notice.
    return NoticeStrip(
      icon: icon,
      title: text,
      surface: StizeColors.of(
        context,
      ).jam.withValues(alpha: official ? 0.20 : 0.13),
    );
  }
}
