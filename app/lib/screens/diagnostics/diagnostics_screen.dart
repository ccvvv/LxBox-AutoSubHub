import 'package:flutter/material.dart';

import '../../controllers/home_controller.dart';
import '../../controllers/subscription_controller.dart';
import '../../services/l10n/locale_controller.dart';
import '../speed_test_screen.dart';
import 'network_quality_tab.dart';
import 'path_mtu_tab.dart';
import 'stun_tab.dart';
import 'url_check_tab.dart';
import 'autohub_tun_probe_tab.dart';
import 'autohub_pipeline_tab.dart';
import '../../widgets/focus_safe_tab_bar_view.dart';

/// §687 — вкладки раздела Diagnostics в порядке показа.
enum DiagnosticsTab { urlCheck, stun, networkQuality, speedTest, pathMtu, autoHubTunProbe, autoHubPipeline }

/// §687 — раздел Diagnostics: URL Check | STUN [UDP] (§774) | Network Quality (§778) | Speed Test | Path MTU (§725). Вкладки держат
/// состояние при переключении (идущий тест не обрывается).
class DiagnosticsScreen extends StatelessWidget {
  const DiagnosticsScreen({
    super.key,
    required this.homeController,
    required this.subscriptionController,
    this.initialTab = DiagnosticsTab.urlCheck,
  });

  final HomeController homeController;
  final SubscriptionController subscriptionController;
  final DiagnosticsTab initialTab;

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: DiagnosticsTab.values.length,
      initialIndex: initialTab.index,
      child: Scaffold(
        appBar: AppBar(
          title: Text(getLocalText.s("Diagnostics")),
          // §778 — четыре вкладки не влезают даже на 411 dp: прокрутка,
          // как у других экранов со многими вкладками.
          bottom: TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: [
              Tab(
                icon: const Icon(Icons.travel_explore),
                text: getLocalText.s("URL Check"),
              ),
              Tab(
                icon: const Icon(Icons.swap_vert),
                text: getLocalText.s("STUN [UDP]"),
              ),
              Tab(
                icon: const Icon(Icons.network_check),
                text: getLocalText.s("Network Quality"),
              ),
              Tab(
                icon: const Icon(Icons.speed_outlined),
                text: getLocalText.s("Speed Test"),
              ),
              Tab(
                icon: const Icon(Icons.straighten),
                text: getLocalText.s("Path MTU"),
              ),
              Tab(
                icon: const Icon(Icons.vpn_lock_outlined),
                text: getLocalText.s("AutoHub TUN"),
              ),
              Tab(
                icon: const Icon(Icons.filter_alt_outlined),
                text: getLocalText.s("AutoHub Probe"),
              ),
            ],
          ),
        ),
        body: FocusSafeTabBarView(
          children: [
            UrlCheckTab(homeController: homeController),
            StunTab(homeController: homeController),
            NetworkQualityTab(homeController: homeController),
            SpeedTestScreen(homeController: homeController, embedded: true),
            const PathMtuTab(),
            AutoHubTunProbeTab(homeController: homeController),
            AutoHubPipelineTab(
              homeController: homeController,
              subscriptionController: subscriptionController,
            ),
          ],
        ),
      ),
    );
  }
}
