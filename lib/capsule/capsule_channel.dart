import 'package:flutter/services.dart';

/// Why the current Wi-Fi could not be read.
enum WifiProblem {
  /// The user did not allow location access (Android needs it for Wi-Fi
  /// names).
  denied,

  /// Location is switched off in the system settings.
  locationOff,

  /// Not connected to a Wi-Fi.
  notConnected,

  /// Not available on this platform.
  unsupported,
}

class WifiResult {
  const WifiResult.ok(String this.ssid) : problem = null;
  const WifiResult.failed(WifiProblem this.problem) : ssid = null;

  final String? ssid;
  final WifiProblem? problem;

  String get message => switch (problem) {
    WifiProblem.denied => 'Wi-Fi 이름을 읽으려면 위치 권한이 필요합니다. 위치는 기기 밖으로 보내지 않습니다.',
    WifiProblem.locationOff => '휴대폰의 위치(GPS)를 켜야 Wi-Fi 이름을 읽을 수 있습니다.',
    WifiProblem.notConnected => '지금 Wi-Fi에 연결되어 있지 않습니다.',
    WifiProblem.unsupported => '이 기기에서는 Wi-Fi 이름을 읽을 수 없습니다.',
    null => '',
  };
}

/// The Android side of time capsules (`CapsuleChannel.kt`): reading the
/// current Wi-Fi name, and an alarm that posts "a capsule opened" at the
/// capsule's date even when the app is closed. Nothing leaves the device.
class CapsuleChannel {
  const CapsuleChannel();

  static const _channel = MethodChannel('gs_note/capsule');

  /// The Wi-Fi this device is on. With [ask], may show the location
  /// permission prompt; without, quietly returns [WifiProblem.denied].
  Future<WifiResult> currentWifi({bool ask = false}) async {
    try {
      final ssid = await _channel.invokeMethod<String>('currentWifi', {
        'ask': ask,
      });
      if (ssid == null || ssid.isEmpty) {
        return const WifiResult.failed(WifiProblem.notConnected);
      }
      return WifiResult.ok(ssid);
    } on PlatformException catch (e) {
      return WifiResult.failed(switch (e.code) {
        'denied' => WifiProblem.denied,
        'location_off' => WifiProblem.locationOff,
        _ => WifiProblem.unsupported,
      });
    } on MissingPluginException {
      return const WifiResult.failed(WifiProblem.unsupported);
    }
  }

  /// Posts a notification at [at] saying a capsule opened. The notification
  /// never contains the note's text.
  Future<void> scheduleOpenAlarm(String noteId, DateTime at) async {
    try {
      await _channel.invokeMethod('schedule', {
        'id': noteId,
        'at': at.millisecondsSinceEpoch,
      });
    } on MissingPluginException {
      // Not on Android (tests): the in-app check still opens it.
    } on PlatformException {
      // Notifications are a nicety; the capsule still opens in the app.
    }
  }

  Future<void> cancelOpenAlarm(String noteId) async {
    try {
      await _channel.invokeMethod('cancel', {'id': noteId});
    } on MissingPluginException {
      // Not on Android.
    } on PlatformException {
      // Nothing scheduled.
    }
  }
}
