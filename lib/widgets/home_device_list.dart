/// Home page connection list: every connection the app has, at the
/// bottom of the home page (tab 0), below the map.
///
/// Sections, in order: DEVICES (discovered + watched + remembered +
/// configured, merged by [HomeDiscovery]), BLUETOOTH (scan-only
/// sightings — SEEN, never CONNECTED), WI-FI (access points the
/// on-device sensor sees), TUNNELS (only rows with something real
/// to say — a stored join, a probe that ran, an ingest URL).
///
/// Every row shows its port when the device is physically connected
/// to the device running Outride: the USB interface address, the
/// local UDP/TCP port, the BLE address — real values only, from
/// [HomeDevice.portLabel]. Where the physical port is genuinely
/// unknown the transport address is shown instead; a port is never
/// invented. Every row that needs the operator says why in plain
/// language and offers exactly one tap, on this page.
library;

import 'package:flutter/material.dart';

import '../services/home_discovery.dart';
import '../state/app_state.dart';
import '../screens/sensors_screen.dart';
import '../theme.dart';

/// The home page's connection list (see the file doc).
class HomeDeviceList extends StatelessWidget {
  const HomeDeviceList({super.key, required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final devices = state.homeDevices;
    final ble = state.homeBleDevices;
    final wifi = state.homeWifiDevices;
    final transports = state.homeTransportDevices;
    final connected =
        devices.where((d) => d.status == HomeDeviceStatus.connected).length;
    final needTap = [
      ...devices,
      ...ble,
      ...wifi,
      ...transports,
    ].where((d) => d.status == HomeDeviceStatus.needsOneTap).length;
    final hasFetch = state.radioConfigs.any((c) => c.driverId == 'fetch');
    final listenError = state.homeDiscovery.listenError;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('CONNECTIONS', style: OutrideType.section()),
        const SizedBox(height: 4),
        Text(
          '$connected CONNECTED${needTap > 0 ? ' · $needTap NEED${needTap == 1 ? 'S' : ''} A TAP' : ''}',
          style: OutrideType.section(10).copyWith(
            color: needTap > 0 ? OutrideColors.amber : OutrideColors.green,
          ),
        ),
        if (state.homeDiscovery.latestPluginFailure != null) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              border: Border.all(color: OutrideColors.amber),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    state.homeDiscovery.latestPluginFailure!.bannerLine,
                    style: OutrideType.section(10)
                        .copyWith(color: OutrideColors.amber, height: 1.6),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 16),
                  color: OutrideColors.amber,
                  tooltip: 'Dismiss',
                  onPressed: state.homeDiscovery.dismissPluginFailure,
                ),
              ],
            ),
          ),
        ],
        if (listenError != null) ...[
          const SizedBox(height: 8),
          Text(
            'LISTENING OFF — $listenError',
            style: OutrideType.section(10)
                .copyWith(color: OutrideColors.red, height: 1.6),
          ),
        ],
        const SizedBox(height: 12),
        _ActionRow(state: state, hasFetch: hasFetch),
        if (state.homeScanError != null) ...[
          const SizedBox(height: 8),
          Text(
            state.homeScanError!,
            style: OutrideType.section(10)
                .copyWith(color: OutrideColors.amber, height: 1.6),
          ),
        ],
        if (!hasFetch) ...[
          const SizedBox(height: 8),
          Text(
            'FETCH BALL NOT ADDED YET — TAP “ADD FETCH BALL” AND THE APP LISTENS ON UDP 49160.',
            style: OutrideType.section(10)
                .copyWith(color: OutrideColors.muted, height: 1.6),
          ),
        ],
        const SizedBox(height: 12),
        _Section(title: 'DEVICES', rows: devices, state: state),
        _Section(title: 'BLUETOOTH', rows: ble, state: state),
        _Section(title: 'WI-FI', rows: wifi, state: state),
        if (transports.isNotEmpty)
          _Section(title: 'TUNNELS', rows: transports, state: state),
      ],
    );
  }
}

/// One-tap actions for the list. Never a settings dive for gear
/// that is already known.
class _ActionRow extends StatelessWidget {
  const _ActionRow({required this.state, required this.hasFetch});

  final AppState state;
  final bool hasFetch;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (!hasFetch)
          ElevatedButton(
            onPressed: () => state.handleHomeTap(
              HomeDevice(
                key: 'fetch@ball-1',
                familyId: 'fetch',
                address: '',
                displayName: 'FETCH BALL',
                role: roleForFamily('fetch'),
                transport: 'UDP 49160',
                status: HomeDeviceStatus.needsOneTap,
                reason: '',
                tapAction: HomeTapAction.addFetchBall,
              ),
            ),
            child: const Text('ADD FETCH BALL'),
          ),
        OutlinedButton(
          style: OutrideButtons.outline,
          onPressed:
              state.homeScanning ? null : () => state.scanNetworkForHome(),
          child: Text(state.homeScanning ? 'SCANNING…' : 'SCAN NETWORK'),
        ),
        OutlinedButton(
          style: OutrideButtons.outline,
          onPressed: state.wifi.ble.scanning ? null : () => state.scanBle(),
          child: Text(state.wifi.ble.scanning ? 'SCANNING…' : 'SCAN BLUETOOTH'),
        ),
        OutlinedButton(
          style: OutrideButtons.outline,
          onPressed: () => state.checkTunnels(),
          child: const Text('CHECK TUNNELS'),
        ),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({
    required this.title,
    required this.rows,
    required this.state,
  });

  final String title;
  final List<HomeDevice> rows;
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 12),
        Text(title, style: OutrideType.section(10)),
        const SizedBox(height: 6),
        if (rows.isEmpty)
          Text('NOTHING HERE YET.',
              style:
                  OutrideType.section(10).copyWith(color: OutrideColors.muted)),
        LayoutBuilder(builder: (context, c) {
          final cols = c.maxWidth >= 900
              ? 3
              : c.maxWidth >= 560
                  ? 2
                  : 1;
          // Symmetric aligned grid (Jeremy, Dec 18): equal-width,
          // equal-height tiles per row; shorter descriptions up
          // top, longer-description tiles settle to the bottom.
          final sorted = [...rows]..sort((a, b) {
              final d = (a.role.length + a.reason.length)
                  .compareTo(b.role.length + b.reason.length);
              return d != 0 ? d : a.displayName.compareTo(b.displayName);
            });
          return Column(children: [
            for (var i = 0; i < sorted.length; i += cols)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var j = 0; j < cols; j++) ...[
                        if (j > 0) const SizedBox(width: 8),
                        Expanded(
                          child: i + j < sorted.length
                              ? _DeviceRow(device: sorted[i + j], state: state)
                              : const SizedBox(),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
          ]);
        }),
      ],
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.device, required this.state});

  final HomeDevice device;
  final AppState state;

  static const Map<HomeDeviceStatus, Color> _statusColors = {
    HomeDeviceStatus.connected: OutrideColors.green,
    HomeDeviceStatus.discovering: OutrideColors.blue,
    HomeDeviceStatus.connecting: OutrideColors.amber,
    HomeDeviceStatus.unavailable: OutrideColors.red,
    HomeDeviceStatus.needsOneTap: OutrideColors.amber,
    HomeDeviceStatus.seen: OutrideColors.blue,
  };

  static const Map<HomeTapAction, String> _tapLabels = {
    HomeTapAction.addFetchBall: 'ADD FETCH BALL',
    HomeTapAction.scanNetwork: 'SCAN NETWORK',
    HomeTapAction.scanBle: 'SCAN BLUETOOTH',
    HomeTapAction.startWifiSensing: 'START WI-FI SENSING',
    HomeTapAction.checkTailscale: 'CHECK',
    HomeTapAction.addRadio: 'ADD',
    HomeTapAction.enableRadio: 'ENABLE',
    HomeTapAction.enableAryaos: 'LISTEN',
    HomeTapAction.enableSparrow: 'LISTEN',
    HomeTapAction.enableAirspace: 'LISTEN',
    HomeTapAction.enableRemoteIdSentinel: 'LISTEN',
    HomeTapAction.enableAdos: 'POLL',
    HomeTapAction.enableMayara: 'POLL',
    HomeTapAction.none: '',
  };

  @override
  Widget build(BuildContext context) {
    final color = _statusColors[device.status] ?? OutrideColors.muted;
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      // Tap a tile: straight to its setting, highlighted (Dec 18).
      onTap: _sensorNameFor(device) == null
          ? null
          : () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => Scaffold(
                  appBar: AppBar(title: const Text('SENSORS')),
                  body: SensorsScreen(
                      state: state, highlightName: _sensorNameFor(device)),
                ),
              )),
      child: OutrideGlassPanel(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: color,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    device.displayName,
                    style: OutrideType.rowValue(OutrideColors.onDark),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                OutrideChip(label: device.statusLabel, color: color),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '${device.role} · ${device.transport}',
              style: OutrideType.rowLabel(),
            ),
            const SizedBox(height: 2),
            Text(
              device.portDisplay,
              style: OutrideType.rowValue(OutrideColors.blue),
            ),
            const SizedBox(height: 2),
            Text(
              device.reason,
              style: OutrideType.rowLabel()
                  .copyWith(color: OutrideColors.dim, height: 1.4),
            ),
            if (device.autoAdded) ...[
              const SizedBox(height: 2),
              Text(
                'ADDED AUTOMATICALLY — HEARD, NOT TAPPED.',
                style: OutrideType.section(10)
                    .copyWith(color: OutrideColors.muted),
              ),
            ],
            if (device.tapAction != HomeTapAction.none) ...[
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton(
                  style: OutrideButtons.outline,
                  onPressed: () => state.handleHomeTap(device),
                  child: Text(_tapLabels[device.tapAction] ?? 'ADD'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  static String? _sensorNameFor(HomeDevice d) => switch (d.familyId) {
        'silvus' => 'Silvus RF Mesh',
        'fetch' => 'Fetch Ball',
        'ble' => 'Bluetooth',
        'wifi' => 'Wi-Fi Sensing',
        'meshtastic' => 'Meshtastic',
        'camera' => 'Camera',
        'sdr' || 'kraken' => 'Spectrum',
        'voxl' => 'VOXL / Modal AI',
        _ => null,
      };
}
