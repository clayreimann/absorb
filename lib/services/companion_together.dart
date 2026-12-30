import 'dart:async';

import 'package:flutter/foundation.dart';

import '../providers/auth_provider.dart';
import '../providers/library_provider.dart';
import 'audio_player_service.dart';
import 'chromecast_service.dart';
import 'companion_service.dart';
import 'progress_sync_service.dart';

/// A book one person plays out loud while others keep their place in it.
class TogetherBook {
  final String id;
  final String itemId;
  final String title;
  final String author;
  final double position;
  final double duration;
  final bool finished;

  /// Counts up with every place the person playing sends.
  final int stamp;

  /// Over, with the last place still to be picked up.
  final bool ended;

  /// Who plays it. Empty on your own.
  final String host;

  /// The place this account was last moved to, by any of its devices.
  final double? kept;

  const TogetherBook({
    required this.id,
    required this.itemId,
    required this.title,
    required this.author,
    required this.position,
    required this.duration,
    required this.finished,
    required this.stamp,
    required this.ended,
    this.host = '',
    this.kept,
  });

  static TogetherBook? read(Object? j) {
    if (j is! Map || j['id'] is! String || j['item'] is! String || j['position'] is! num) return null;
    return TogetherBook(
      id: j['id'] as String,
      itemId: j['item'] as String,
      title: '${j['title'] ?? ''}',
      author: '${j['author'] ?? ''}',
      position: (j['position'] as num).toDouble(),
      duration: (j['duration'] as num?)?.toDouble() ?? 0,
      finished: j['finished'] == true,
      stamp: (j['stamp'] as num?)?.toInt() ?? 0,
      ended: j['ended'] == true,
      host: '${j['host'] ?? ''}',
      kept: (j['kept'] as num?)?.toDouble(),
    );
  }
}

/// Where someone who was asked stands.
enum TogetherAnswer { asked, joined, no, left }

typedef TogetherPerson = ({String id, String name, TogetherAnswer answer});

class TogetherState {
  final TogetherBook? hosting;
  final List<TogetherPerson> people;
  final List<TogetherBook> following;
  final List<TogetherBook> asked;

  const TogetherState({this.hosting, this.people = const [], this.following = const [], this.asked = const []});

  static TogetherState? read(Map<String, dynamic>? j) {
    if (j == null || j['following'] is! List || j['asked'] is! List) return null;
    final hosting = j['hosting'];
    return TogetherState(
      hosting: TogetherBook.read(hosting),
      people: [
        if (hosting is Map)
          for (final p in (hosting['people'] as List? ?? const []))
            if (p is Map && p['id'] is String)
              (
                id: p['id'] as String,
                name: '${p['name'] ?? ''}',
                answer: TogetherAnswer.values.asNameMap()[p['state']] ?? TogetherAnswer.asked,
              ),
      ],
      following: (j['following'] as List).map(TogetherBook.read).whereType<TogetherBook>().toList(),
      asked: (j['asked'] as List).map(TogetherBook.read).whereType<TogetherBook>().toList(),
    );
  }
}

/// This account's own place in one book, as the follower's side needs it.
abstract class OwnPlace {
  /// Playing here, by hand, right now.
  bool get playing;

  /// The server's record of it, or null when there is none or it was not
  /// reached.
  Future<Map<String, dynamic>?> read();
  Future<bool> write(double position, double duration, {required bool finished});

  /// Shows a record just written in the app.
  void show(Map<String, dynamic> record);
}

class _ServerPlace implements OwnPlace {
  final AuthProvider auth;
  final LibraryProvider lib;
  final String itemId;

  _ServerPlace(this.auth, this.lib, this.itemId);

  @override
  bool get playing => CompanionTogether.isPlayingHere(itemId);

  @override
  Future<Map<String, dynamic>?> read() async {
    final api = auth.apiService;
    if (api == null) return null;
    // Listening from an offline stretch goes up first, or it would land on
    // top of the place written here.
    final sync = ProgressSyncService();
    if (await sync.hasPendingSync(itemId)) {
      await sync.flushPendingSync(api: api);
      if (await sync.hasPendingSync(itemId)) return null;
    }
    return api.getItemProgress(itemId);
  }

  @override
  Future<bool> write(double position, double duration, {required bool finished}) async {
    final api = auth.apiService;
    if (api == null) return false;
    try {
      return await api.updateProgress(
        itemId,
        currentTime: finished ? duration : position,
        duration: duration,
        isFinished: finished ? true : null,
      );
    } catch (_) {
      return false;
    }
  }

  @override
  void show(Map<String, dynamic> record) => lib.takeOwnProgress({...record, 'libraryItemId': itemId});
}

enum FollowResult {
  /// The account is where the person playing is.
  kept,

  /// Nothing new, or it could not be done just now.
  waiting,

  /// They went on by themselves, so following stopped.
  wentOwnWay,
}

/// Listening together, through the Absorb companion: one person plays a book
/// out loud and the people beside them have their own place in it kept in
/// step. The person playing sends where they are, and each follower's own
/// app writes that to their own account.
class CompanionTogether {
  CompanionTogether._();

  static const _sendEvery = Duration(seconds: 15);
  static const _askEvery = Duration(seconds: 60);

  // How far a place can be from where it was put before it counts as moved.
  // BookOrbit keeps a percent for some books, which is not exact.
  static const _moved = 10.0;
  static const _landed = 30.0;

  /// What the companion last said. Null before the first answer, and on a
  /// server that does not offer this.
  static final ValueNotifier<TogetherState?> state = ValueNotifier(null);

  /// Moves when following a book stopped because this person went on alone.
  static final ValueNotifier<TogetherBook?> stoppedFollowing = ValueNotifier(null);

  static String? _account;
  static AuthProvider? _auth;
  static DateTime? _lastAsk;
  static bool _busy = false;
  // The place each followed book was last kept at, so a round with nothing
  // new costs the server nothing.
  static final _done = <String, int>{};

  static ({double position, double duration, bool finished})? _unsent;
  static DateTime? _lastSent;
  static Timer? _sendTimer;
  static bool _sending = false;

  static Future<CompanionSession?> session(AuthProvider auth) async {
    final s = await CompanionService.instance.session(auth);
    return s != null && s.info.hasTogether ? s : null;
  }

  static bool isPlayingHere(String itemId) {
    final player = AudioPlayerService();
    if (player.isPlaying && player.currentItemId == itemId && player.currentEpisodeId == null) return true;
    final cast = ChromecastService();
    return cast.isPlaying && cast.castingItemId == itemId;
  }

  static String _key(AuthProvider auth) => '${auth.serverUrl}|${auth.username}';

  static void _useAccount(AuthProvider auth) {
    _auth = auth;
    final account = _key(auth);
    if (_account == account) return;
    _account = account;
    _lastAsk = null;
    _unsent = null;
    _sendTimer?.cancel();
    _sendTimer = null;
    _done.clear();
    state.value = null;
  }

  static bool _isStill(String? account) => account == _account;

  static Future<bool> _request(
    CompanionSession s,
    String method,
    String path, {
    Map<String, dynamic>? body,
    Map<String, String>? query,
  }) async {
    final account = _account;
    final said = await CompanionService.instance.requestWithReason(s, method, path, body: body, query: query);
    if (said == null || !_isStill(account)) return false;
    if (said.status == 200) {
      final now = TogetherState.read(said.body);
      if (now != null) state.value = now;
      return now != null;
    }
    // It ended meanwhile: find out what is left.
    if (said.status == 404 && method != 'GET') _lastAsk = null;
    return false;
  }

  /// One round: what is going on, and this account's place in what it
  /// follows. Can be called often; with nothing going on it paces itself.
  static Future<void> tick(AuthProvider auth, LibraryProvider lib, {bool force = false}) async {
    if (auth.isSignedOut || lib.isOffline) return;
    _useAccount(auth);
    if (_busy) return;
    final now = DateTime.now();
    final active = state.value != null && (state.value!.hosting != null || state.value!.following.isNotEmpty);
    if (!force && !active && _lastAsk != null && now.difference(_lastAsk!) < _askEvery) return;
    _busy = true;
    try {
      final account = _account;
      _lastAsk = now;
      final s = await session(auth);
      if (!_isStill(account)) return;
      if (s == null) {
        state.value = null;
        return;
      }
      if (!await _request(s, 'GET', 'together') || !_isStill(account)) return;
      ProgressSyncService.onSaved = _onSaved;
      if (_unsent != null) unawaited(_send());
      for (final b in [...state.value!.following]) {
        if (!_isStill(account)) return;
        await _followNow(s, auth, lib, b);
      }
    } finally {
      _busy = false;
    }
  }

  static Future<void> _followNow(CompanionSession s, AuthProvider auth, LibraryProvider lib, TogetherBook b) async {
    if (_done[b.id] == b.stamp && !isPlayingHere(b.itemId)) return;
    final result = await follow(s, b, _ServerPlace(auth, lib, b.itemId));
    if (result == FollowResult.kept) _done[b.id] = b.stamp;
    if (result == FollowResult.wentOwnWay && !b.ended) stoppedFollowing.value = b;
  }

  /// Moves [own] to where [b] is, unless this person went on by themselves:
  /// their own listening is never written over.
  @visibleForTesting
  static Future<FollowResult> follow(CompanionSession s, TogetherBook b, OwnPlace own) async {
    if (own.playing) return _leave(s, b);
    final before = await own.read();
    final at = (before?['currentTime'] as num?)?.toDouble();
    final kept = b.kept;
    if (kept != null) {
      if (at == null) return FollowResult.waiting;
      final finishedAlone = before?['isFinished'] == true && !b.finished;
      if (finishedAlone || (at - kept).abs() > _moved) {
        // Another device of theirs may have kept it further along since
        // this was asked.
        if (!await _request(s, 'GET', 'together')) return FollowResult.waiting;
        final now = state.value?.following.where((x) => x.id == b.id).firstOrNull;
        if (now == null || now.kept != kept) return FollowResult.waiting;
        return _leave(s, b);
      }
    }
    if (own.playing) return FollowResult.waiting;
    if (!await own.write(b.position, b.duration, finished: b.finished)) return FollowResult.waiting;
    // What the server made of it, since a refused write can look like one
    // that went through.
    final after = await own.read();
    final landed = (after?['currentTime'] as num?)?.toDouble() ?? 0;
    final there = after != null &&
        (b.finished ? after['isFinished'] == true : (landed - b.position).abs() <= _landed);
    if (!there) {
      debugPrint('[Together] ${b.itemId} did not land at ${b.position}s, trying again later');
      return FollowResult.waiting;
    }
    own.show(after);
    final told = await _request(s, 'PUT', 'together/kept',
        body: {'id': b.id, 'position': landed, 'stamp': b.stamp});
    return told ? FollowResult.kept : FollowResult.waiting;
  }

  static Future<FollowResult> _leave(CompanionSession s, TogetherBook b) async {
    debugPrint('[Together] ${b.itemId} was played here on its own, no longer following');
    return await _request(s, 'PUT', 'together/answer', body: {'id': b.id, 'join': false})
        ? FollowResult.wentOwnWay
        : FollowResult.waiting;
  }

  /// Plays [itemId] for the people in [to], or asks more of them along.
  static Future<bool> start(
    AuthProvider auth, {
    required String itemId,
    required String title,
    required String author,
    required double position,
    required double duration,
    required Iterable<String> to,
  }) async {
    _useAccount(auth);
    final s = await session(auth);
    if (s == null) return false;
    ProgressSyncService.onSaved = _onSaved;
    return _request(s, 'POST', 'together', body: {
      'item': itemId,
      'title': title,
      'author': author,
      'position': position,
      'duration': duration,
      'to': to.toList(),
    });
  }

  static Future<bool> stop(AuthProvider auth) async {
    // Where they stopped goes first, so nobody is left a few seconds behind.
    await _send();
    final id = state.value?.hosting?.id;
    if (id == null) return true;
    final s = await session(auth);
    return s != null && await _request(s, 'DELETE', 'together', query: {'id': id});
  }

  static Future<bool> answer(AuthProvider auth, TogetherBook b, {required bool join}) async {
    _useAccount(auth);
    final s = await session(auth);
    return s != null && await _request(s, 'PUT', 'together/answer', body: {'id': b.id, 'join': join});
  }

  // Every place this device saves while playing or casting comes through
  // here.
  static void _onSaved(String itemId, double position, double duration, bool finished) {
    final auth = _auth;
    if (auth == null || auth.isSignedOut || _key(auth) != _account) return;
    if (state.value?.hosting?.itemId != itemId) return;
    _unsent = (position: position, duration: duration, finished: finished);
    final since = _lastSent == null ? _sendEvery : DateTime.now().difference(_lastSent!);
    // A pause goes out at once: the phone may be put away right after.
    if (finished || since >= _sendEvery || !isPlayingHere(itemId)) {
      unawaited(_send());
    } else {
      _sendTimer ??= Timer(_sendEvery - since, () => unawaited(_send()));
    }
  }

  static Future<void> _send() async {
    final auth = _auth;
    final place = _unsent;
    final id = state.value?.hosting?.id;
    if (_sending || auth == null || place == null || id == null) return;
    _sending = true;
    _sendTimer?.cancel();
    _sendTimer = null;
    _unsent = null;
    _lastSent = DateTime.now();
    final account = _account;
    var sent = false;
    try {
      final s = await session(auth);
      if (!_isStill(account)) return;
      sent = s != null &&
          await _request(s, 'PUT', 'together/place', body: {
            'id': id,
            'position': place.position,
            'duration': place.duration,
            if (place.finished) 'finished': true,
          });
    } finally {
      _sending = false;
      if (_isStill(account)) {
        // Tried again with the next save, or the next round.
        if (!sent) {
          _unsent ??= place;
        } else if (_unsent != null) {
          _sendTimer ??= Timer(isPlayingHere(state.value?.hosting?.itemId ?? '') ? _sendEvery : Duration.zero,
              () => unawaited(_send()));
        }
      }
    }
  }
}
