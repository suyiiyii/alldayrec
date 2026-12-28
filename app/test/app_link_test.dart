import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/app_link.dart';

void main() {
  test('Live Activity deep links map to the three destinations', () {
    expect(appLinkTarget('alldayrec://live'), AppLink.live);
    expect(appLinkTarget('alldayrec://device'), AppLink.device);
    expect(appLinkTarget('alldayrec://upload'), AppLink.upload);
    expect(appLinkTarget('ALLDAYREC://Device'), AppLink.device);
  });

  test('other or malformed links are ignored', () {
    for (final raw in [null, '', 'https://live', 'alldayrec://', 'alldayrec://unknown', 'live', 'alldayrec:device', 'alldayrec:///live']) {
      expect(appLinkTarget(raw), isNull, reason: '$raw');
    }
  });
}
