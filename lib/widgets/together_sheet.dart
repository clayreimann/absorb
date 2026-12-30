import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/app_localizations.dart';
import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import '../services/audio_player_service.dart';
import '../services/chromecast_service.dart';
import '../services/companion_recommendations.dart';
import '../services/companion_together.dart';
import 'adaptive_modal.dart';
import 'overlay_toast.dart';
import 'small_cover.dart';

/// Picks who is listening to a book beside you, shows who said yes, and
/// stops it again.
Future<void> showTogetherSheet(
  BuildContext context, {
  required String itemId,
  required String title,
  required String author,
  required double duration,
}) {
  return showAdaptiveActionMenu<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) => _TogetherSheet(itemId: itemId, title: title, author: author, duration: duration),
  );
}

class _TogetherSheet extends StatefulWidget {
  final String itemId;
  final String title;
  final String author;
  final double duration;

  const _TogetherSheet({required this.itemId, required this.title, required this.author, required this.duration});

  @override
  State<_TogetherSheet> createState() => _TogetherSheetState();
}

class _TogetherSheetState extends State<_TogetherSheet> {
  final _picked = <String>{};
  List<ServerPerson>? _people;
  bool _loading = true;
  bool _working = false;
  Timer? _look;

  @override
  void initState() {
    super.initState();
    _load();
    // Answers show up while the sheet is open.
    _look = Timer.periodic(const Duration(seconds: 5), (_) {
      if (CompanionTogether.state.value?.hosting != null) _tick();
    });
  }

  @override
  void dispose() {
    _look?.cancel();
    super.dispose();
  }

  Future<void> _tick() =>
      CompanionTogether.tick(context.read<AuthProvider>(), context.read<LibraryProvider>(), force: true);

  Future<void> _load() async {
    final session = await CompanionTogether.session(context.read<AuthProvider>());
    if (!mounted) return;
    final people = session == null ? null : await CompanionRecommendations.people(session);
    if (!mounted) return;
    await _tick();
    if (!mounted) return;
    setState(() {
      _people = people;
      _loading = false;
    });
  }

  double _position() {
    final cast = ChromecastService();
    if (cast.isCasting && cast.castingItemId == widget.itemId) return cast.castPosition.inMilliseconds / 1000.0;
    final player = AudioPlayerService();
    if (player.currentItemId == widget.itemId && player.currentEpisodeId == null) {
      return player.position.inMilliseconds / 1000.0;
    }
    final mine = context.read<LibraryProvider>().getProgressData(widget.itemId);
    return mine?['isFinished'] == true ? 0 : (mine?['currentTime'] as num?)?.toDouble() ?? 0;
  }

  Future<void> _do(Future<bool> Function(AuthProvider auth) what) async {
    if (_working) return;
    setState(() => _working = true);
    final ok = await what(context.read<AuthProvider>());
    if (!mounted) return;
    setState(() {
      _working = false;
      if (ok) _picked.clear();
    });
    if (!ok) {
      showOverlayToast(context, AppLocalizations.of(context)!.togetherFailed, icon: Icons.error_outline_rounded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final quiet = tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant);
    return ValueListenableBuilder<TogetherState?>(
      valueListenable: CompanionTogether.state,
      builder: (context, state, _) {
        final hosting = state?.hosting?.itemId == widget.itemId ? state!.hosting : null;
        final following = state?.following.where((b) => b.itemId == widget.itemId && !b.ended).firstOrNull;
        final answers = hosting == null
            ? const <String, TogetherAnswer>{}
            : {for (final p in state!.people) p.id: p.answer};
        final people = _people ?? const <ServerPerson>[];
        String name(ServerPerson p) => p.name.isEmpty ? l.unknown : p.name;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
              child: Row(children: [
                SmallCover(itemId: widget.itemId, size: 48),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(l.togetherTitle, style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                    Text(widget.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                  ]),
                ),
              ]),
            ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (following != null) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Text(l.togetherFollowing(following.host.isEmpty ? l.unknown : following.host), style: quiet),
              ),
              _end(
                OutlinedButton(
                  onPressed: _working
                      ? null
                      : () => _do((auth) => CompanionTogether.answer(auth, following, join: false)),
                  child: Text(l.togetherLeave),
                ),
              ),
            ] else if (people.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: Text(_people == null ? l.togetherFailed : l.recommendNoPeople, style: quiet),
              )
            else ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(hosting == null ? l.togetherExplain : l.togetherHosting, style: quiet),
              ),
              for (final p in people)
                if (answers[p.id] case TogetherAnswer.asked || TogetherAnswer.joined)
                  ListTile(
                    leading: Icon(answers[p.id] == TogetherAnswer.joined
                        ? Icons.check_circle_rounded
                        : Icons.hourglass_empty_rounded),
                    title: Text(name(p)),
                    subtitle: Text(
                        answers[p.id] == TogetherAnswer.joined ? l.togetherStateJoined : l.togetherStateAsked),
                  )
                else
                  CheckboxListTile(
                    value: _picked.contains(p.id),
                    title: Text(name(p)),
                    subtitle: switch (answers[p.id]) {
                      TogetherAnswer.no => Text(l.togetherStateNo),
                      TogetherAnswer.left => Text(l.togetherStateLeft),
                      _ => null,
                    },
                    onChanged: _working
                        ? null
                        : (on) => setState(() => on == true ? _picked.add(p.id) : _picked.remove(p.id)),
                  ),
              const SizedBox(height: 8),
              _end(Wrap(spacing: 8, children: [
                if (hosting != null)
                  OutlinedButton(
                    onPressed: _working ? null : () => _do(CompanionTogether.stop),
                    child: Text(l.togetherStop),
                  ),
                if (hosting == null || _picked.isNotEmpty)
                  FilledButton(
                    onPressed: _picked.isEmpty || _working
                        ? null
                        : () => _do((auth) => CompanionTogether.start(
                              auth,
                              itemId: widget.itemId,
                              title: widget.title,
                              author: widget.author,
                              position: _position(),
                              duration: widget.duration,
                              to: {..._picked},
                            )),
                    child: Text(l.togetherAsk),
                  ),
              ])),
            ],
          ]),
        );
      },
    );
  }

  Widget _end(Widget child) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Align(alignment: AlignmentDirectional.centerEnd, child: child),
      );
}
