// CompareCommitsPane: the Compare tab's commit list (spec page 12's
// `Commits · N`). The wire carries oids only (`git rev-list left..right`);
// each row reads its subject from the commit-meta cache History fills, and
// asks for the rows it builds rather than the whole range -- user ruling
// 「commit 看能不能跟 history 資料共用」.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/commit_meta.dart';
import 'package:gbm_flutter/data/models/signature.dart';
import 'package:gbm_flutter/data/repositories/repo_identity.dart';
import 'package:gbm_flutter/data/repositories/repo_session_repository.dart';
import 'package:gbm_flutter/features/compare/widgets/compare_commits_pane.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/gbm_row.dart';

import '../../support/fake_repo_session.dart';

final RepoIdentity _identity = RepoIdentity.forWorkDir('/test/repo');

CommitMeta _meta(String oid, String subject) {
  const Signature author = Signature(
    name: '',
    email: '',
    when: 0,
    tzOffsetMinutes: 0,
  );
  return CommitMeta(
    oid: oid,
    tree: '',
    parents: const <String>[],
    author: author,
    committer: author,
    subject: subject,
    body: '',
    signedCommit: false,
  );
}

// The varying part leads, so each oid's 7-char hash is distinct.
String _oid(int i) => i.toRadixString(16).padLeft(7, '0').padRight(40, 'f');

Future<FakeRepoSessionController> _pump(
  WidgetTester tester, {
  required List<String>? oids,
  Map<String, CommitMeta> cache = const <String, CommitMeta>{},
  double height = 400,
}) async {
  final FakeRepoSessionController fake = FakeRepoSessionController(
    _identity,
    RepoSessionState(isOpen: true, commitMetaCache: cache),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        repoSessionProvider(_identity).overrideWith((ref) => fake),
      ],
      child: MaterialApp(
        theme: buildGbmTheme(GbmThemeVariant.darkTechnical),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 236,
              height: height,
              child: CompareCommitsPane(identity: _identity, oids: oids),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return fake;
}

List<List<String>> _metaRequests(FakeRepoSessionController fake) =>
    <List<String>>[
      for (final FakeCommand c in fake.commandLog)
        if (c.name == 'requestCommitMeta') c.args['oids']! as List<String>,
    ];

void main() {
  testWidgets('the header counts the oids and each row shows subject + '
      '7-char hash from the shared cache', (tester) async {
    final List<String> oids = <String>[_oid(1), _oid(2), _oid(3)];
    await _pump(
      tester,
      oids: oids,
      cache: <String, CommitMeta>{
        for (final String oid in oids) oid: _meta(oid, 'Subject of $oid'),
      },
    );

    expect(find.text('COMMITS · 3'), findsOneWidget);
    expect(find.byType(GbmRow), findsNWidgets(3));
    for (final String oid in oids) {
      expect(find.text('Subject of $oid'), findsOneWidget);
      expect(find.text(oid.substring(0, 7)), findsOneWidget);
    }
  });

  testWidgets('a row whose meta is not cached shows the hash alone, no '
      'spinner', (tester) async {
    await _pump(tester, oids: <String>[_oid(9)]);

    expect(find.text(_oid(9).substring(0, 7)), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  testWidgets('meta is requested once, for the built rows only, skipping '
      'cached oids', (tester) async {
    final List<String> oids = <String>[for (int i = 0; i < 200; i++) _oid(i)];
    final FakeRepoSessionController fake = await _pump(
      tester,
      oids: oids,
      cache: <String, CommitMeta>{oids[1]: _meta(oids[1], 'cached')},
    );

    final List<List<String>> requests = _metaRequests(fake);
    expect(requests, hasLength(1));
    final List<String> asked = requests.single;
    expect(asked, contains(oids[0]));
    expect(asked, isNot(contains(oids[1])));
    expect(asked, isNot(contains(oids[199])));
    // Every asked oid is one the list actually built.
    final Set<String> built = <String>{
      // Rows in the cache extent are built but offstage.
      for (final Element e
          in find.byType(GbmRow, skipOffstage: false).evaluate())
        (e.widget.key! as ValueKey<String>).value,
    };
    expect(built.containsAll(asked), isTrue);
  });

  testWidgets('scrolling asks only for rows not asked before', (tester) async {
    final List<String> oids = <String>[for (int i = 0; i < 200; i++) _oid(i)];
    final FakeRepoSessionController fake = await _pump(tester, oids: oids);
    final List<String> first = _metaRequests(fake).single;

    await tester.drag(find.byType(ListView), const Offset(0, -2000));
    await tester.pump();

    final List<List<String>> requests = _metaRequests(fake);
    expect(requests, hasLength(2));
    expect(requests[1].toSet().intersection(first.toSet()), isEmpty);
  });

  testWidgets('scrolling back does not re-ask rows still awaiting a reply', (
    tester,
  ) async {
    // The fake never answers, so the first screenful stays uncached: only the
    // pane's own memory of what it asked for keeps it from asking again.
    final List<String> oids = <String>[for (int i = 0; i < 200; i++) _oid(i)];
    final FakeRepoSessionController fake = await _pump(tester, oids: oids);
    final List<String> first = _metaRequests(fake).single;

    await tester.drag(find.byType(ListView), const Offset(0, -2000));
    await tester.pump();
    await tester.drag(find.byType(ListView), const Offset(0, 4000));
    await tester.pump();

    final List<String> later = <String>[
      for (final List<String> r in _metaRequests(fake).skip(1)) ...r,
    ];
    expect(later.toSet().intersection(first.toSet()), isEmpty);
  });

  testWidgets('a row hovers with surfaceHover but a tap selects nothing', (
    tester,
  ) async {
    final List<String> oids = <String>[_oid(1), _oid(2)];
    await _pump(tester, oids: oids);

    final InkWell ink = tester.widget<InkWell>(
      find.descendant(
        of: find.byType(GbmRow).first,
        matching: find.byType(InkWell),
      ),
    );
    final BuildContext context = tester.element(find.byType(GbmRow).first);
    expect(ink.onTap, isNotNull, reason: 'InkWell hovers only when enabled');
    expect(ink.hoverColor, context.gbmColors.surfaceHover);

    await tester.tap(find.byType(GbmRow).first);
    await tester.pump();
    expect(
      tester
          .widgetList<GbmRow>(find.byType(GbmRow))
          .where((GbmRow r) => r.selected),
      isEmpty,
    );
  });

  // C1 (read-failure-states-spec.html §6): a failed compare has no list to
  // count, so the heading carries no number -- ruling 「沒結果時只寫 COMMITS」.
  // A real empty list still counts.
  testWidgets('with no result the header says COMMITS with no count', (
    tester,
  ) async {
    await _pump(tester, oids: null);

    expect(find.text('COMMITS'), findsOneWidget);
    expect(find.textContaining('COMMITS ·'), findsNothing);
  });

  testWidgets('an empty result still counts: COMMITS · 0', (tester) async {
    await _pump(tester, oids: const <String>[]);

    expect(find.text('COMMITS · 0'), findsOneWidget);
  });
}
