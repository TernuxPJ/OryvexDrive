import 'package:flutter_test/flutter_test.dart';
import 'package:oryvex_drive/models/proxy_config.dart';
import 'package:oryvex_drive/services/proxy_service.dart';

void main() {
  group('ProxyConfig models', () {
    test('supports only SOCKS5, SOCKS4, and HTTP types', () {
      expect(
        ProxyType.values,
        const <ProxyType>[ProxyType.socks5, ProxyType.socks4, ProxyType.http],
      );
    });

    test('round-trips ProxySettings JSON accurately', () {
      const settings = ProxySettings(
        mode: ProxyMode.custom,
        autoSwitch: true,
        selectedProxyId: 'p1',
        proxies: <ProxyEntry>[
          ProxyEntry(
            id: 'p1',
            type: ProxyType.socks5,
            host: '127.0.0.1',
            port: 10808,
            username: 'alice',
            password: 'secret',
          ),
          ProxyEntry(
            id: 'p2',
            type: ProxyType.socks4,
            host: '127.0.0.1',
            port: 10804,
          ),
          ProxyEntry(
            id: 'p3',
            type: ProxyType.http,
            host: '127.0.0.1',
            port: 10809,
          ),
        ],
      );

      final restored = ProxySettings.fromJson(settings.toJson());
      expect(restored.mode, ProxyMode.custom);
      expect(restored.autoSwitch, true);
      expect(restored.selectedProxyId, 'p1');
      expect(restored.proxies.length, 3);
      expect(restored.activeCustomProxy?.type, ProxyType.socks5);
      expect(restored.activeCustomProxy?.username, 'alice');
      expect(restored.proxies[1].type, ProxyType.socks4);
      expect(restored.proxies[2].type, ProxyType.http);
    });
  });

  group('ProxyService parsing', () {
    test('parses Windows Registry ProxyServer formats', () {
      final single = ProxyService.parseWindowsProxyServer('127.0.0.1:10809');
      expect(single?.type, ProxyType.http);
      expect(single?.host, '127.0.0.1');
      expect(single?.port, 10809);

      final multi = ProxyService.parseWindowsProxyServer(
        'http=127.0.0.1:10809;https=127.0.0.1:10810;socks=127.0.0.1:10808',
      );
      expect(multi?.type, ProxyType.http);
      expect(multi?.port, 10810);

      final socksOnly =
          ProxyService.parseWindowsProxyServer('socks=127.0.0.1:10808');
      expect(socksOnly?.type, ProxyType.socks5);
      expect(socksOnly?.port, 10808);
    });

    test('parses proxy URLs with credentials and schemes', () {
      final s5 = ProxyService.parseProxyUrl('socks5://u1:p1@127.0.0.1:1080');
      expect(s5?.type, ProxyType.socks5);
      expect(s5?.username, 'u1');
      expect(s5?.password, 'p1');
      expect(s5?.port, 1080);

      final s4 = ProxyService.parseProxyUrl('socks4a://10.0.0.2:4145');
      expect(s4?.type, ProxyType.socks4);
      expect(s4?.host, '10.0.0.2');
      expect(s4?.port, 4145);

      final http = ProxyService.parseProxyUrl('http://proxy.local:8080');
      expect(http?.type, ProxyType.http);
      expect(http?.host, 'proxy.local');
      expect(http?.port, 8080);
    });
  });
}
