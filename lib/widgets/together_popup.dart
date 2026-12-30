import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/app_localizations.dart';
import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import '../services/audio_player_service.dart';
import '../services/chromecast_service.dart';
import '../services/companion_together.dart';
import '../utils/duration_format.dart';
import 'overlay_toast.dart';
import 'small_cover.dart';

/// Asks someone whether to keep their place along with the person playing a
/// book beside them. Nothing of theirs moves before they say yes.
class TogetherPopup {
  TogetherPopup._();

  static bool _busy = false;
  // By account, so one that could not be answered does not keep coming back.
  static final _shownTo = <String, Set<String>>{};

  static bool get showing => _busy;

  static Future<void> check(BuildContext context) async {
    if (_busy) return;
    final auth = context.read<AuthProvider>();
    final shown = _shownTo.putIfAbsent('${auth.serverUrl}|${auth.username}', () => <String>{});
    final b = CompanionTogether.state.value?.asked.where((x) => !shown.contains(x.id)).firstOrNull;
    if (b == null) return;
    _busy = true;
    try {
      shown.add(b.id);
      final join = await _ask(context, b);
      if (join == null || !context.mounted) return;
      if (join) {
        await _join(context, auth, b);
      } else {
        await CompanionTogether.answer(auth, b, join: false);
      }
    } finally {
      _busy = false;
    }
  }

  static Future<void> _join(BuildContext context, AuthProvider auth, TogetherBook b) async {
    final l = AppLocalizations.of(context)!;
    final lib = context.read<LibraryProvider>();
    final api = auth.apiService;
    final item = api == null ? null : await api.getLibraryItem(b.itemId);
    if (api == null || item == null) {
      if (context.mounted) showOverlayToast(context, l.togetherCannotOpen, icon: Icons.error_outline_rounded);
      return;
    }
    if (CompanionTogether.isPlayingHere(b.itemId)) {
      final cast = ChromecastService();
      if (cast.isPlaying && cast.castingItemId == b.itemId) {
        await cast.pause();
      } else {
        await AudioPlayerService().pause();
      }
    }
    // Hearing a finished book again, the same as playing it again would.
    if (!b.finished && lib.getProgressData(b.itemId)?['isFinished'] == true) {
      lib.unblockFromAbsorbing(b.itemId);
      await api.startReread(b.itemId).timeout(const Duration(seconds: 4), onTimeout: () => false);
    }
    final joined = await CompanionTogether.answer(auth, b, join: true);
    if (joined) await CompanionTogether.tick(auth, lib, force: true);
    if (!context.mounted) return;
    showOverlayToast(
      context,
      joined ? l.togetherJoined(b.host.isEmpty ? l.unknown : b.host) : l.togetherFailed,
      icon: joined ? Icons.group_rounded : Icons.error_outline_rounded,
    );
  }

  static Future<bool?> _ask(BuildContext context, TogetherBook b) {
    final lib = context.read<LibraryProvider>();
    final mine = lib.getProgressData(b.itemId);
    final finished = mine?['isFinished'] == true;
    final at = (mine?['currentTime'] as num?)?.toDouble() ?? 0;
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        final l = AppLocalizations.of(ctx)!;
        final cs = Theme.of(ctx).colorScheme;
        final tt = Theme.of(ctx).textTheme;
        final who = b.host.isEmpty ? l.unknown : b.host;
        final quiet = tt.bodySmall?.copyWith(color: cs.onSurfaceVariant);
        return AlertDialog(
          icon: const Icon(Icons.group_rounded),
          title: Text(b.ended ? l.togetherAskedAfterTitle(who) : l.togetherAskedTitle(who)),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  SmallCover(itemId: b.itemId, size: 56),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(b.title.isEmpty ? l.unknown : b.title,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                      if (b.author.isNotEmpty)
                        Text(b.author, maxLines: 1, overflow: TextOverflow.ellipsis, style: quiet),
                    ]),
                  ),
                ]),
                const SizedBox(height: 12),
                Text(b.ended ? l.togetherAskedAfterBody : l.togetherAskedBody, style: tt.bodyMedium),
                const SizedBox(height: 8),
                Text(l.togetherTheirPlace(formatHm(b.position)), style: quiet),
                Text(finished ? l.togetherYoursFinished : l.togetherYourPlace(formatHm(at)), style: quiet),
              ]),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(l.togetherNo)),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(l.togetherYes)),
          ],
        );
      },
    );
  }
}
