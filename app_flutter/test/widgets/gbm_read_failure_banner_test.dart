// A read-failure banner's message is one line, cut with `…` when it overflows
// (read-failure-states-spec.html §5; ruling 「併入 S3c，改成一行（建議）」):
// the full text is one Open log away. GbmWarningBanner's other users have no
// Open log, so it keeps wrapping.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbm_flutter/data/models/git_error.dart';
import 'package:gbm_flutter/theme/gbm_theme.dart';
import 'package:gbm_flutter/theme/tokens.dart';
import 'package:gbm_flutter/widgets/gbm_banner.dart';
import 'package:gbm_flutter/widgets/gbm_read_failure_banner.dart';

final GitError _error = GitError.fromJson(<String, dynamic>{
  'code': 2,
  'codeName': 'CommandFailed',
  'message': 'fatal: bad object',
  'detail': '',
  'argv': <String>['git', 'log'],
  'exitCode': 128,
});

final String _long = 'fatal: ${'x' * 400}';

Future<double> _height(WidgetTester tester, Widget banner) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildGbmTheme(GbmThemeVariant.values.first),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: 300, child: banner),
        ),
      ),
    ),
  );
  return tester.getSize(find.byType(banner.runtimeType)).height;
}

void main() {
  testWidgets('a long message stays one line, cut with an ellipsis', (
    tester,
  ) async {
    final double short = await _height(
      tester,
      GbmReadFailureBanner(message: 'fatal: x', error: _error),
    );
    final double long = await _height(
      tester,
      GbmReadFailureBanner(message: _long, error: _error),
    );

    expect(long, short);
    final Text text = tester.widget<Text>(find.text(_long));
    expect(text.maxLines, 1);
    expect(text.overflow, TextOverflow.ellipsis);
    expect(tester.takeException(), isNull);
  });

  testWidgets('GbmWarningBanner without the read-failure widget still wraps', (
    tester,
  ) async {
    final double short = await _height(
      tester,
      const GbmWarningBanner(message: 'fatal: x'),
    );
    final double long = await _height(tester, GbmWarningBanner(message: _long));

    expect(long, greaterThan(short));
  });
}
