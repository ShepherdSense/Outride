/// Universal plug-in detection (Jeremy, Dec 15 2026): identify,
/// auto-connect where safe, plain reason where not, never fake
/// CONNECTED.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:outride/services/home_discovery.dart';
import 'package:outride/services/plugin_probe.dart';
import 'package:outride/services/radio_driver.dart';

void main() {
  group('classifyPlugIn', () {
    test('camera by class and name', () {
      expect(classifyPlugIn('Integrated Camera', 'Camera').kind,
          PlugInKind.camera);
      expect(classifyPlugIn('Logitech C920', 'Media').kind,
          PlugInKind.camera);
    });
    test('radios and serial sensors', () {
      expect(classifyPlugIn('Silvus SC4200', 'Net').familyId, 'silvus');
      expect(classifyPlugIn('Heltec LoRa (COM5)', 'Ports').familyId,
          'meshtastic');
      expect(classifyPlugIn('CP210x USB to UART (COM3)', 'Ports').kind,
          PlugInKind.sensor);
      expect(classifyPlugIn('Mystery Gadget', 'USB').kind,
          PlugInKind.unknown);
    });
  });

  group('plainConnectFailure', () {
    test('maps raw errors to plain cause + next step', () {
      expect(plainConnectFailure('SocketException: Connection refused').cause,
          contains('refused'));
      expect(plainConnectFailure('TimeoutException').nextStep,
          contains('power'));
      expect(plainConnectFailure('Access is denied').cause,
          contains('denied'));
      expect(plainConnectFailure('device busy').cause, contains('another app'));
    });
  });

  group('reportForUsbDevice', () {
    test('camera connects via list-first, deactivated by default', () {
      final r = reportForUsbDevice(
          instanceId: 'a', name: 'USB Camera', deviceClass: 'Camera',
          status: 'OK');
      expect(r.outcome, PlugInOutcome.connecting);
      expect(r.reason, contains('deactivated until you ACTIVATE'));
    });
    test('meshtastic USB explains why it cannot auto-connect', () {
      final r = reportForUsbDevice(
          instanceId: 'b', name: 'Heltec (COM5)', deviceClass: 'Ports',
          status: 'OK', comPort: 'COM5');
      expect(r.outcome, PlugInOutcome.cannotConnect);
      expect(r.bannerLine, contains("CAN'T CONNECT"));
      expect(r.nextStep, contains('TCP 4403'));
    });
    test('driver problem wins over kind', () {
      final r = reportForUsbDevice(
          instanceId: 'c', name: 'USB Camera', deviceClass: 'Camera',
          status: 'Error');
      expect(r.outcome, PlugInOutcome.cannotConnect);
      expect(r.reason, contains('driver problem'));
    });
  });

  group('UsbPlugInWatcher', () {
    test('baseline silent, new plug reported, replug re-reported', () async {
      var rows = <UsbDeviceRow>[
        const UsbDeviceRow(
            instanceId: 'cam1', name: 'Cam', deviceClass: 'Camera',
            status: 'OK'),
      ];
      final reports = <PlugInReport>[];
      final w = UsbPlugInWatcher(
          onReport: reports.add, listDevices: () async => rows);
      await w.pollOnce();
      expect(reports, isEmpty); // baseline
      rows = [
        ...rows,
        const UsbDeviceRow(
            instanceId: 'heltec', name: 'Heltec (COM5)',
            deviceClass: 'Ports', status: 'OK', comPort: 'COM5'),
      ];
      await w.pollOnce();
      expect(reports.length, 1);
      await w.pollOnce();
      expect(reports.length, 1); // no repeat spam
      rows = rows.sublist(0, 1);
      await w.pollOnce();
      rows = [
        ...rows,
        const UsbDeviceRow(
            instanceId: 'heltec', name: 'Heltec (COM5)',
            deviceClass: 'Ports', status: 'OK', comPort: 'COM5'),
      ];
      await w.pollOnce();
      expect(reports.length, 2); // replug
    });

    test('driver-problem device reported once even in baseline', () async {
      final reports = <PlugInReport>[];
      final w = UsbPlugInWatcher(
        onReport: reports.add,
        listDevices: () async => const [
          UsbDeviceRow(
              instanceId: 'bad', name: 'Unknown Device',
              deviceClass: 'USB', status: 'Error'),
        ],
      );
      await w.pollOnce();
      await w.pollOnce();
      expect(reports.length, 1);
      expect(reports.single.outcome, PlugInOutcome.cannotConnect);
    });
  });

  group('HomeDiscovery plug-in rows', () {
    HomeDiscovery make() => HomeDiscovery(
          watchers: const [],
          onCandidate: (_) async {},
          onAnnounce: (_) async {},
          onFetchTraffic: () async {},
          ensureListening: (_) async {},
          releaseListening: (_) {},
        );

    test('failure banners and rows UNAVAILABLE, never CONNECTED', () {
      final d = make();
      d.notePlugInReport(reportForUsbDevice(
          instanceId: 'x', name: 'Heltec (COM5)', deviceClass: 'Ports',
          status: 'OK', comPort: 'COM5'));
      expect(d.latestPluginFailure, isNotNull);
      final row = d.devices.single;
      expect(row.status, HomeDeviceStatus.unavailable);
      expect(row.reason, contains("Can't auto-connect"));
      d.dismissPluginFailure();
      expect(d.latestPluginFailure, isNull);
      d.dispose();
    });

    test('unrelated connecting report does NOT hide failure banner', () {
      final d = make();
      d.notePlugInReport(reportForUsbDevice(
          instanceId: 'x', name: 'Heltec (COM5)', deviceClass: 'Ports',
          status: 'OK'));
      d.notePlugInReport(reportForUsbDevice(
          instanceId: 'y', name: 'USB Camera', deviceClass: 'Camera',
          status: 'OK'));
      expect(d.latestPluginFailure, isNotNull);
      expect(
          d.devices.any((e) => e.status == HomeDeviceStatus.connecting),
          isTrue);
      expect(
          d.devices.any((e) => e.status == HomeDeviceStatus.connected),
          isFalse);
      d.dispose();
    });

    test('unplug clears row+banner; config landing clears family row', () {
      final d = make();
      d.notePlugInReport(reportForUsbDevice(
          instanceId: 'x', name: 'Heltec (COM5)', deviceClass: 'Ports',
          status: 'OK', comPort: 'COM5'));
      d.notePlugInCleared('x');
      expect(d.latestPluginFailure, isNull);
      expect(d.devices, isEmpty);
      d.notePlugInReport(reportForUsbDevice(
          instanceId: 'y', name: 'Heltec (COM5)', deviceClass: 'Ports',
          status: 'OK', comPort: 'COM5'));
      d.syncConfigs(
        [RadioConfig(driverId: 'meshtastic', address: '192.168.1.9')],
        polling: false,
        statusByKey: const {},
      );
      expect(d.latestPluginFailure, isNull);
      expect(d.devices.where((e) => e.key.startsWith('plugin@')), isEmpty);
      d.dispose();
    });
  });
}