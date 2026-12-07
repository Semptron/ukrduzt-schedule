import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ukrduzt_app/widget_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('ua.edu.kart.schedule/widget');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      _calls.add(call);
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    _calls.clear();
  });

  test('publishGroupToWidget sends setWidgetGroup with the group id', () async {
    await publishGroupToWidget('101-ЛЛГ-з26');
    expect(_calls, hasLength(1));
    expect(_calls.single.method, 'setWidgetGroup');
    expect(_calls.single.arguments, {'group': '101-ЛЛГ-з26'});
  });

  test('publishGroupToWidget includes api_base when given', () async {
    await publishGroupToWidget(
      '201-ІКСТ-з25',
      apiBaseUrl: 'https://staging.example.com',
    );
    expect(_calls.single.method, 'setWidgetGroup');
    expect(
      _calls.single.arguments,
      {'group': '201-ІКСТ-з25', 'api_base': 'https://staging.example.com'},
    );
  });

  test('refreshWidget sends refreshWidget method', () async {
    await refreshWidget();
    expect(_calls, hasLength(1));
    expect(_calls.single.method, 'refreshWidget');
  });

  test('publishGroupToWidget swallows PlatformException', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'no-such-handler');
    });
    await publishGroupToWidget('101-ЛЛГ-з26');
  });

  test('publishGroupToWidget swallows MissingPluginException', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      throw MissingPluginException();
    });
    await publishGroupToWidget('101-ЛЛГ-з26');
  });

  test('refreshWidget swallows MissingPluginException', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      throw MissingPluginException();
    });
    await refreshWidget();
  });
}

final List<MethodCall> _calls = <MethodCall>[];
