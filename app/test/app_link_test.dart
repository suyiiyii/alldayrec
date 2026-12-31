import 'package:flutter_test/flutter_test.dart';
import 'package:live_record/app_link.dart';

void main() {
  test('Live Activity deep links map to destinations including conversation detail', () {
    expect(appLinkTarget('alldayrec://live'), AppLink.live);
    expect(appLinkTarget('alldayrec://device'), AppLink.device);
    expect(appLinkTarget('alldayrec://upload'), AppLink.upload);
    expect(appLinkTarget('ALLDAYREC://Device'), AppLink.device);
    expect(appLinkTarget('alldayrec://conversation/c20261230010000'), AppLink.conversation);
    expect(appLinkConversationId('alldayrec://conversation/c20261230010000'), 'c20261230010000');
    expect(appLinkTarget('alldayrec://widget/toggle'), AppLink.widgetToggle);
    expect(appLinkTarget('ALLDAYREC://WIDGET/TOGGLE'), AppLink.widgetToggle);
  });

  test('other or malformed links are ignored', () {
    for (final raw in [
      null,
      '',
      'https://live',
      'alldayrec://',
      'alldayrec://unknown',
      'alldayrec://widget',
      'alldayrec://widget/other',
      'alldayrec://widget/toggle/extra',
      'live',
      'alldayrec:device',
      'alldayrec:///live',
      'alldayrec://conversation',
      'alldayrec://conversation/',
      'alldayrec://conversation/..',
      'alldayrec://conversation/a/b',
      'alldayrec://conversation/bad%20id',
    ]) {
      expect(appLinkTarget(raw), isNull, reason: '$raw');
      expect(appLinkConversationId(raw), isNull, reason: '$raw');
    }
  });
}
