import 'dart:js_interop';
import 'dart:js_interop_unsafe';

const firebaseApiKey = 'AIzaSyCbbBPvlWvmOvI6Is8PYXNpJ78N03AYcyU';
const firebaseAppId = '1:47929674141:web:0606fd3354256f51860774';
const firebaseMessagingSenderId = '47929674141';
const firebaseProjectId = 'health-data-server';
const firebaseStorageBucket = 'health-data-server.appspot.com';
const firebaseMeasurementId = 'G-1V10QYSSHG';

@JS('firebase')
external FirebaseJs? get _firebase;

class FirebaseClient {
  bool _analyticsReady = false;
  String? _screen;

  void startAnalytics() {
    final fb = _firebase;
    if (fb == null || fb.isUndefinedOrNull || _analyticsReady) return;
    try {
      try {
        fb.initializeApp(
          FirebaseOptions(
            apiKey: firebaseApiKey,
            projectId: firebaseProjectId,
            storageBucket: firebaseStorageBucket,
            messagingSenderId: firebaseMessagingSenderId,
            appId: firebaseAppId,
            measurementId: firebaseMeasurementId,
          ),
        );
      } catch (error) {
        if (!'$error'.contains('already exists')) rethrow;
      }
      fb.analytics();
      _analyticsReady = true;
    } catch (_) {}
  }

  void logScreen(String path) {
    if (path.isEmpty || path == _screen) return;
    _screen = path;
    _logEvent('screen_view', {'firebase_screen': path});
  }

  void logDataReceived({
    required bool hdsCloud,
    required String dataType,
    required String dataSource,
  }) {
    _logEvent('data_received', {
      'hds_cloud_enabled': hdsCloud,
      'data_type': dataType,
      'data_source': dataSource,
    });
  }

  void _logEvent(String name, Map<String, Object> parameters) {
    if (!_analyticsReady) return;
    final params = JSObject();
    for (final MapEntry(:key, :value) in parameters.entries) {
      params[key] = switch (value) {
        final bool item => item.toJS,
        final num item => item.toJS,
        final String item => item.toJS,
        _ => '$value'.toJS,
      };
    }
    try {
      _firebase!.analytics().logEvent(name, params);
    } catch (_) {}
  }
}

@JS()
@anonymous
extension type FirebaseOptions._(JSObject _) implements JSObject {
  external factory FirebaseOptions({
    required String apiKey,
    required String projectId,
    required String storageBucket,
    required String messagingSenderId,
    required String appId,
    required String measurementId,
  });
}

extension type FirebaseJs._(JSObject _) implements JSObject {
  external void initializeApp(FirebaseOptions options);
  external FirebaseAnalytics analytics();
}

extension type FirebaseAnalytics._(JSObject _) implements JSObject {
  external void logEvent(String name, [JSObject? params]);
}
