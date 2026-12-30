import 'dart:convert';

import 'package:absorb/providers/auth_provider.dart';
import 'package:absorb/services/api_service.dart';
import 'package:absorb/services/companion_service.dart';
import 'package:absorb/services/companion_together.dart';
import 'package:absorb/services/progress_sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Api extends Fake implements ApiService {
  @override
  Map<String, String> get customHeaders => const {};
  @override
  Future<Map<String, String>> renewedMediaHeaders() async => const {'Authorization': 'Bearer ben'};
}

class _Auth extends Fake implements AuthProvider {
  _Auth(this.username);
  @override
  final String username;
  @override
  final ApiService apiService = _Api();
  @override
  bool get isSignedOut => false;
  @override
  String get serverUrl => 'http://books.example';
  @override
  String get activeServerUrl => serverUrl;
}

class _Place implements OwnPlace {
  Map<String, dynamic>? record;
  final writes = <double>[];
  final shown = <Map<String, dynamic>>[];
  bool refuse = false;
  @override
  bool playing = false;

  _Place([double? at, bool finished = false])
      : record = at == null ? null : {'currentTime': at, 'isFinished': finished};

  @override
  Future<Map<String, dynamic>?> read() async => record;
  @override
  Future<bool> write(double position, double duration, {required bool finished}) async {
    writes.add(position);
    if (!refuse) record = {'currentTime': finished ? duration : position, 'isFinished': finished};
    return true;
  }

  @override
  void show(Map<String, dynamic> r) => shown.add(r);
}

Map<String, dynamic> _book({double position = 500, double? kept, bool finished = false, int stamp = 3}) => {
      'id': 's1', 'item': 'book', 'title': 'Dune', 'author': 'Herbert', 'position': position, 'duration': 1000.0,
      'finished': finished, 'stamp': stamp, 'ended': finished, 'host': 'ben', 'kept': kept,
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final asked = <(String, String, Map<String, dynamic>?)>[];
  late Map<String, dynamic> says;
  var status = 200;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    asked.clear();
    status = 200;
    says = {'hosting': null, 'following': [], 'asked': []};
    CompanionTogether.state.value = null;
    CompanionService.testClient = MockClient((req) async {
      final path = req.url.path.replaceFirst('/absorb/companion/', '');
      if (path == 'capabilities') {
        return http.Response(jsonEncode({'name': 'absorb-companion', 'api': 1, 'features': ['together']}), 200);
      }
      asked.add((req.method, path, req.body.isEmpty ? null : jsonDecode(req.body) as Map<String, dynamic>));
      return http.Response(jsonEncode(says), status);
    });
  });
  tearDown(() {
    CompanionService.testClient = null;
    ProgressSyncService.onSaved = null;
  });

  Future<FollowResult> follow(Map<String, dynamic> book, _Place own) async {
    final s = await CompanionTogether.session(_Auth('anna'));
    return CompanionTogether.follow(s!, TogetherBook.read(book)!, own);
  }

  group('following', () {
    test('moves the place, shows it, and says so', () async {
      final own = _Place(20);
      expect(await follow(_book(), own), FollowResult.kept);
      expect(own.writes, [500]);
      expect(own.shown.single['currentTime'], 500);
      expect('${asked.single}', '(PUT, together/kept, {id: s1, position: 500.0, stamp: 3})');
    });

    test('a book never opened before is followed too', () async {
      expect(await follow(_book(), _Place()), FollowResult.kept);
    });

    test('a finish is carried over', () async {
      final own = _Place(480);
      expect(await follow(_book(position: 1000, kept: 480, finished: true), own), FollowResult.kept);
      expect(own.record!['isFinished'], isTrue);
    });

    test('someone who listened on alone keeps their own place', () async {
      final own = _Place(800);
      says = {'hosting': null, 'following': [_book(kept: 450)], 'asked': []};
      expect(await follow(_book(kept: 450), own), FollowResult.wentOwnWay);
      expect(own.writes, isEmpty);
      expect('${asked.last}', '(PUT, together/answer, {id: s1, join: false})');
    });

    test('someone who finished it alone stays finished', () async {
      final own = _Place(450, true);
      says = {'hosting': null, 'following': [_book(kept: 450)], 'asked': []};
      expect(await follow(_book(kept: 450), own), FollowResult.wentOwnWay);
      expect(own.writes, isEmpty);
    });

    test('another device of theirs keeping it further along is not leaving', () async {
      final own = _Place(520);
      says = {'hosting': null, 'following': [_book(position: 520, kept: 520, stamp: 4)], 'asked': []};
      expect(await follow(_book(kept: 450), own), FollowResult.waiting);
      expect(own.writes, isEmpty);
      expect(asked.where((a) => a.$2 == 'together/answer'), isEmpty);
    });

    test('playing it by hand stops following', () async {
      final own = _Place(450)..playing = true;
      expect(await follow(_book(kept: 450), own), FollowResult.wentOwnWay);
      expect(own.writes, isEmpty);
    });

    test('a write the server did not take is not reported as kept', () async {
      final own = _Place(20)..refuse = true;
      expect(await follow(_book(), own), FollowResult.waiting);
      expect(asked, isEmpty);
      expect(own.shown, isEmpty);
    });

    test('with a place kept before, a server that does not answer moves nothing', () async {
      final own = _Place();
      expect(await follow(_book(kept: 450), own), FollowResult.waiting);
      expect(own.writes, isEmpty);
    });
  });

  group('playing', () {
    Future<void> begin() async {
      says = {'hosting': {..._book(), 'people': [{'id': 'a', 'name': 'anna', 'state': 'asked'}]}, 'following': [], 'asked': []};
      expect(
        await CompanionTogether.start(_Auth('ben'),
            itemId: 'book', title: 'Dune', author: 'Herbert', position: 500, duration: 1000, to: ['a']),
        isTrue,
      );
      expect(CompanionTogether.state.value!.people.single.answer, TogetherAnswer.asked);
      asked.clear();
    }

    Future<void> save(String item, double at, {bool? finished}) async {
      await ProgressSyncService().saveLocal(itemId: item, currentTime: at, duration: 1000, speed: 1, isFinished: finished);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    test('sends the places saved for that book and no other', () async {
      await begin();
      await save('other', 5);
      expect(asked, isEmpty);
      await save('book', 512);
      expect('${asked.single}', '(PUT, together/place, {id: s1, position: 512.0, duration: 1000.0})');
    });

    test('only finishing now counts as finished, not having finished once', () async {
      await save('book', 1000, finished: true);
      await begin();
      await save('book', 30);
      expect(asked.last.$3!.containsKey('finished'), isFalse);
      await save('book', 1000, finished: true);
      expect(asked.last.$3!['finished'], isTrue);
    });

    test('a place that could not be sent goes out before stopping', () async {
      await begin();
      status = 502;
      await save('book', 600);
      status = 200;
      asked.clear();
      expect(await CompanionTogether.stop(_Auth('ben')), isTrue);
      expect([for (final a in asked) (a.$1, a.$2)], [('PUT', 'together/place'), ('DELETE', 'together')]);
      expect(asked.first.$3!['position'], 600.0);
    });
  });
}
