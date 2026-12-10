import 'package:integration_test/integration_test_driver.dart';

/// `flutter drive --profile --driver=test_driver/perf_driver.dart --target=integration_test/perf_test.dart`
/// 把帧耗时汇总写进 build/perf.json。
Future<void> main() => integrationDriver(
      responseDataCallback: (data) async {
        if (data != null) await writeResponseData(data, testOutputFilename: 'perf');
      },
    );
