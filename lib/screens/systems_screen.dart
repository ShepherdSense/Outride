import 'package:flutter/material.dart';

import '../state/app_state.dart';
import '../theme.dart';
import '../widgets/home_device_list.dart';
import 'radios_networks_screen.dart';
import 'sensors_screen.dart';

/// Systems (Jeremy, Dec 16): replaces the AI section. Everything
/// connected lives here — devices, connections, radios — with
/// activated/deactivated state, so Home stays a clean map.
/// Sensors keep their own section; this page links into it.
class SystemsScreen extends StatelessWidget {
  const SystemsScreen({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) => ListView(
        padding: const EdgeInsets.fromLTRB(18, 4, 18, 18),
        children: [
          const Text('SYSTEMS',
              style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w900,
                  color: OutrideColors.onDark,
                  letterSpacing: 1)),
          const SizedBox(height: 4),
          Text(
            state.polling
                ? 'Monitoring running. Green = reporting, grey = deactivated / not reporting, red = fault.'
                : 'Monitoring paused — press START on Home. Systems below show last known state.',
            style: const TextStyle(color: OutrideColors.dim, height: 1.4),
          ),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(
                        builder: (_) => RadiosNetworksScreen(state: state))),
                icon: const Icon(Icons.router),
                label: const Text('RADIOS & NETWORKS'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(
                        builder: (_) => Scaffold(
                            appBar: AppBar(title: const Text('SENSORS')),
                            body: SensorsScreen(state: state)))),
                icon: const Icon(Icons.tune),
                label: const Text('SENSORS'),
              ),
            ),
          ]),
          const SizedBox(height: 14),
          HomeDeviceList(state: state),
        ],
      ),
    );
  }
}
