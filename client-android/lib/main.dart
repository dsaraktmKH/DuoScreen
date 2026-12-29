import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:web_socket_channel/status.dart' as ws_status;
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const DuoScreenApp());
}

const Color _bgDark = Color(0xFF0B1120);
const Color _surfaceDark = Color(0xFF111827);
const Color _surfaceElevated = Color(0xFF0F172A);
const Color _borderDark = Color(0xFF1E293B);
const Color _accentBlue = Color(0xFF2563EB);
const Color _accentCyan = Color(0xFF38BDF8);
const Color _accentGreen = Color(0xFF34D399);
const Color _accentAmber = Color(0xFFFBBF24);
const Color _accentRed = Color(0xFFF87171);

const List<String> _scalePresets = [
  '100% (Native)',
  '85%',
  '75%',
  '50%',
  'Max 1920px',
  'Max 1600px',
  'Max 1280px',
  'Max 960px',
];

class ConnectionConfig {
  final String host;
  final int port;
  final String token;
  final String deviceName;
  final String? serverName;

  const ConnectionConfig({
    required this.host,
    required this.port,
    required this.token,
    required this.deviceName,
    this.serverName,
  });

  Uri toWebSocketUri() {
    final params = <String, String>{
      'device': deviceName.trim().isEmpty ? 'Android Phone' : deviceName.trim(),
    };
    if (token.trim().isNotEmpty) {
      params['token'] = token.trim();
    }
    return Uri(
      scheme: 'ws',
      host: host.trim(),
      port: port,
      path: '/',
      queryParameters: params,
    );
  }

  static ConnectionConfig? parseQr(String raw, String deviceName) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    // 1. DuoScreen JSON QR payload
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map<String, dynamic>) {
          final host = (decoded['host'] ?? '').toString().trim();
          final portVal = decoded['port'];
          final port = portVal is int
              ? portVal
              : int.tryParse(portVal?.toString() ?? '') ?? 8765;
          final token = (decoded['token'] ?? '').toString().trim();
          final name = decoded['name']?.toString();
          if (host.isNotEmpty && port >= 1 && port <= 65535) {
            return ConnectionConfig(
              host: host,
              port: port,
              token: token,
              deviceName: deviceName,
              serverName: name,
            );
          }
        }
      } catch (_) {
        return null;
      }
    }

    // 2. Fallback: ws://host:port/?token=...
    final uri = Uri.tryParse(trimmed);
    if (uri != null &&
        (uri.scheme == 'ws' || uri.scheme == 'wss') &&
        uri.host.isNotEmpty) {
      return ConnectionConfig(
        host: uri.host,
        port: uri.hasPort ? uri.port : 8765,
        token: uri.queryParameters['token'] ?? '',
        deviceName: deviceName,
      );
    }

    return null;
  }
}

const int _defaultServerPort = 8765;
const int _discoveryUdpPort = 8766;

class DiscoveredServer {
  final String host;
  final int port;
  final String name;
  final bool? pinRequired; // null when discovered via TCP fallback
  final bool viaUdp;

  const DiscoveredServer({
    required this.host,
    required this.port,
    required this.name,
    this.pinRequired,
    this.viaUdp = true,
  });

  String get key => '$host:$port';
}

class MonitorInfo {
  final int index;
  final String label;
  final int width;
  final int height;

  const MonitorInfo({
    required this.index,
    required this.label,
    required this.width,
    required this.height,
  });

  factory MonitorInfo.fromJson(Map<String, dynamic> json) {
    return MonitorInfo(
      index: (json['index'] as num?)?.toInt() ?? 0,
      label: (json['label'] ?? 'Display').toString(),
      width: (json['width'] as num?)?.toInt() ?? 1920,
      height: (json['height'] as num?)?.toInt() ?? 1080,
    );
  }
}

enum TouchMode { touch, hover, scroll, zoom }

class DuoScreenApp extends StatelessWidget {
  const DuoScreenApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'DuoScreen',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: _bgDark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: _accentBlue,
          brightness: Brightness.dark,
          surface: _surfaceDark,
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: _surfaceElevated,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: _borderDark),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: _borderDark),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: _accentCyan, width: 1.5),
          ),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        ),
      ),
      home: const ConnectScreen(),
    );
  }
}

class ConnectScreen extends StatefulWidget {
  const ConnectScreen({super.key});

  @override
  State<ConnectScreen> createState() => _ConnectScreenState();
}

class _ConnectScreenState extends State<ConnectScreen> {
  final _hostCtrl = TextEditingController();
  final _portCtrl = TextEditingController(text: '8765');
  final _pinCtrl = TextEditingController();
  final _deviceCtrl = TextEditingController(text: 'Android Phone');

  String? _errorText;
  bool _loadingPrefs = true;

  bool _searching = false;
  String? _searchStatus;
  int _searchGeneration = 0;
  RawDatagramSocket? _udpSocket;
  final List<DiscoveredServer> _discovered = [];

  @override
  void initState() {
    super.initState();
    _loadSavedPrefs();
  }

  @override
  void dispose() {
    _searchGeneration++;
    _udpSocket?.close();
    _udpSocket = null;
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _pinCtrl.dispose();
    _deviceCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadSavedPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      _hostCtrl.text = prefs.getString('last_host') ?? '';
      _portCtrl.text = (prefs.getInt('last_port') ?? _defaultServerPort).toString();
      _pinCtrl.text = prefs.getString('last_pin') ?? '';
      _deviceCtrl.text = prefs.getString('device_name') ?? 'Android Phone';
    } finally {
      if (mounted) {
        setState(() => _loadingPrefs = false);
        // Automatically look for DuoScreen servers on the same Wi-Fi.
        _searchServers();
      }
    }
  }

  void _upsertDiscoveredServer(DiscoveredServer server) {
    final idx = _discovered.indexWhere((s) => s.key == server.key);
    if (idx >= 0) {
      final existing = _discovered[idx];
      // Prefer richer UDP metadata over TCP fallback entry.
      if (server.viaUdp || !existing.viaUdp) {
        _discovered[idx] = server;
      }
    } else {
      _discovered.add(server);
    }
    _discovered.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  Future<void> _searchServers() async {
    final gen = ++_searchGeneration;
    _udpSocket?.close();
    _udpSocket = null;

    final port = int.tryParse(_portCtrl.text.trim()) ?? _defaultServerPort;
    final scanPort = (port >= 1 && port <= 65535) ? port : _defaultServerPort;

    if (mounted) {
      setState(() {
        _searching = true;
        _discovered.clear();
        _searchStatus = 'Searching Wi-Fi for DuoScreen servers...';
      });
    }

    final broadcastTargets = <InternetAddress>{
      InternetAddress('255.255.255.255'),
    };
    final subnetPrefixes = <String>[];
    final ownIps = <String>{};

    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (ip.startsWith('127.') || ip.startsWith('169.254.')) continue;
          ownIps.add(ip);
          final parts = ip.split('.');
          if (parts.length == 4) {
            final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
            if (!subnetPrefixes.contains(prefix)) {
              subnetPrefixes.add(prefix);
            }
            broadcastTargets.add(InternetAddress('$prefix.255'));
          }
        }
      }
    } catch (_) {}

    // Layer 1: Fast UDP broadcast discovery on port 8766 (gets PC name & pinRequired).
    RawDatagramSocket? udp;
    try {
      udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      udp.broadcastEnabled = true;
      _udpSocket = udp;
      final probeBytes = utf8.encode('{"type":"duoscreen_discover","v":1}');

      udp.listen((RawSocketEvent event) {
        if (event != RawSocketEvent.read || !mounted || gen != _searchGeneration) {
          return;
        }
        final dg = udp?.receive();
        if (dg == null) return;
        try {
          final raw = utf8.decode(dg.data, allowMalformed: true);
          final json = jsonDecode(raw);
          if (json is! Map<String, dynamic>) return;
          if (json['type'] != 'duoscreen_server') return;
          final host = (json['host'] ?? dg.address.address).toString().trim();
          final p = (json['port'] as num?)?.toInt() ?? scanPort;
          final name = (json['name'] ?? 'DuoScreen PC').toString().trim();
          final pinReq = json['pinRequired'] as bool?;
          if (host.isEmpty) return;
          setState(() {
            _upsertDiscoveredServer(
              DiscoveredServer(
                host: host,
                port: p,
                name: name.isEmpty ? 'DuoScreen PC' : name,
                pinRequired: pinReq,
                viaUdp: true,
              ),
            );
            _searchStatus = 'Found ${_discovered.length} server(s).';
          });
        } catch (_) {}
      });

      void sendProbes() {
        if (gen != _searchGeneration) return;
        for (final target in broadcastTargets) {
          try {
            udp?.send(probeBytes, target, _discoveryUdpPort);
          } catch (_) {}
        }
      }

      sendProbes();
      Timer(const Duration(milliseconds: 400), sendProbes);
      Timer(const Duration(milliseconds: 1000), sendProbes);
    } catch (_) {}

    // Layer 2: Parallel TCP probe fallback on scanPort (finds server even if UDP 8766 is blocked).
    if (subnetPrefixes.isNotEmpty) {
      final candidates = <String>[];
      final prefix = subnetPrefixes.first;
      for (var i = 1; i <= 254; i++) {
        final ip = '$prefix.$i';
        if (!ownIps.contains(ip)) {
          candidates.add(ip);
        }
      }
      const batchSize = 32;
      for (var start = 0; start < candidates.length; start += batchSize) {
        if (!mounted || gen != _searchGeneration) break;
        final end = math.min(start + batchSize, candidates.length);
        final batch = candidates.sublist(start, end);
        await Future.wait(
          batch.map((ip) async {
            if (gen != _searchGeneration) return;
            if (_discovered.any((s) => s.host == ip && s.port == scanPort && s.viaUdp)) {
              return;
            }
            Socket? sock;
            try {
              sock = await Socket.connect(
                ip,
                scanPort,
                timeout: const Duration(milliseconds: 280),
              );
              if (mounted && gen == _searchGeneration) {
                setState(() {
                  _upsertDiscoveredServer(
                    DiscoveredServer(
                      host: ip,
                      port: scanPort,
                      name: 'DuoScreen Server',
                      pinRequired: null,
                      viaUdp: false,
                    ),
                  );
                  _searchStatus = 'Found ${_discovered.length} server(s).';
                });
              }
            } catch (_) {
            } finally {
              sock?.destroy();
            }
          }),
        );
      }
    } else {
      await Future.delayed(const Duration(milliseconds: 1800));
    }

    if (gen == _searchGeneration) {
      udp?.close();
      if (_udpSocket == udp) {
        _udpSocket = null;
      }
      if (mounted) {
        setState(() {
          _searching = false;
          _searchStatus = _discovered.isEmpty
              ? 'No server found. Make sure Start Server is clicked and both devices share the same Wi-Fi.'
              : 'Found ${_discovered.length} server(s) on your Wi-Fi.';
        });
      }
    }
  }

  Future<void> _connectToDiscovered(DiscoveredServer server) async {
    _hostCtrl.text = server.host;
    _portCtrl.text = server.port.toString();
    final deviceName = _deviceCtrl.text.trim().isEmpty
        ? 'Android Phone'
        : _deviceCtrl.text.trim();

    if (server.pinRequired == false) {
      _pinCtrl.text = '';
      setState(() => _errorText = null);
      await _launchViewer(
        ConnectionConfig(
          host: server.host,
          port: server.port,
          token: '',
          deviceName: deviceName,
          serverName: server.name,
        ),
      );
      return;
    }

    // Prompt for pairing PIN (pre-filled with last saved PIN if user entered one).
    final pinInputCtrl = TextEditingController(text: _pinCtrl.text.trim());
    final submittedPin = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: _surfaceDark,
        title: Text('Connect to ${server.name}'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${server.host}:${server.port}',
              style: const TextStyle(color: _accentCyan, fontSize: 13),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: pinInputCtrl,
              autofocus: true,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: server.pinRequired == true
                    ? 'Enter 6-digit Pairing PIN'
                    : 'Pairing PIN (leave blank if off)',
                prefixIcon: const Icon(Icons.lock_outline_rounded),
              ),
              onSubmitted: (val) => Navigator.of(ctx).pop(val.trim()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(null),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(pinInputCtrl.text.trim()),
            style: FilledButton.styleFrom(backgroundColor: _accentBlue),
            child: const Text('Connect'),
          ),
        ],
      ),
    );
    pinInputCtrl.dispose();

    if (submittedPin == null || !mounted) return;
    _pinCtrl.text = submittedPin;
    setState(() => _errorText = null);
    await _launchViewer(
      ConnectionConfig(
        host: server.host,
        port: server.port,
        token: submittedPin,
        deviceName: deviceName,
        serverName: server.name,
      ),
    );
  }

  Future<void> _savePrefs(ConnectionConfig config) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_host', config.host);
    await prefs.setInt('last_port', config.port);
    await prefs.setString('last_pin', config.token);
    await prefs.setString('device_name', config.deviceName);
  }

  Future<void> _openQrScanner() async {
    final result = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const QrScannerScreen()),
    );
    if (result == null || !mounted) return;

    final deviceName = _deviceCtrl.text.trim().isEmpty
        ? 'Android Phone'
        : _deviceCtrl.text.trim();
    final parsed = ConnectionConfig.parseQr(result, deviceName);
    if (parsed == null) {
      setState(() {
        _errorText = 'Unrecognized QR code. Scan the QR shown in DuoScreen Server.';
      });
      return;
    }

    _hostCtrl.text = parsed.host;
    _portCtrl.text = parsed.port.toString();
    _pinCtrl.text = parsed.token;
    setState(() => _errorText = null);
    await _launchViewer(parsed);
  }

  Future<void> _connectManually() async {
    final host = _hostCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim());
    if (host.isEmpty) {
      setState(() => _errorText = 'Enter your Windows PC LAN IP address.');
      return;
    }
    if (port == null || port < 1 || port > 65535) {
      setState(() => _errorText = 'Enter a valid port (1–65535).');
      return;
    }

    setState(() => _errorText = null);
    final config = ConnectionConfig(
      host: host,
      port: port,
      token: _pinCtrl.text.trim(),
      deviceName: _deviceCtrl.text.trim().isEmpty
          ? 'Android Phone'
          : _deviceCtrl.text.trim(),
    );
    await _launchViewer(config);
  }

  Future<void> _launchViewer(ConnectionConfig config) async {
    await _savePrefs(config);
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => ScreenViewerScreen(config: config)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: _loadingPrefs
            ? const Center(child: CircularProgressIndicator())
            : SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const SizedBox(height: 8),
                        // Header Branding (matches Windows server logo)
                        Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(14),
                              child: Image.asset(
                                'assets/duoscreen_logo.png',
                                width: 52,
                                height: 52,
                                fit: BoxFit.cover,
                              ),
                            ),
                            const SizedBox(width: 14),
                            const Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'DuoScreen',
                                  style: TextStyle(
                                    fontSize: 26,
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFFF8FAFC),
                                  ),
                                ),
                                Text(
                                  'Wireless Windows Display & Touch Control',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF94A3B8),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),

                        // LAN Server Auto-Discovery Card
                        Container(
                          padding: const EdgeInsets.all(18),
                          decoration: BoxDecoration(
                            color: _surfaceDark,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: _borderDark),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  const Expanded(
                                    child: Text(
                                      'Find Server on Wi-Fi',
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color: Color(0xFFF1F5F9),
                                      ),
                                    ),
                                  ),
                                  FilledButton.icon(
                                    onPressed: _searching ? null : _searchServers,
                                    icon: _searching
                                        ? const SizedBox(
                                            width: 14,
                                            height: 14,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 2,
                                              color: Colors.white,
                                            ),
                                          )
                                        : const Icon(Icons.search_rounded, size: 18),
                                    label: Text(_searching ? 'Scanning...' : 'Search'),
                                    style: FilledButton.styleFrom(
                                      backgroundColor: _accentBlue,
                                      foregroundColor: Colors.white,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 14,
                                        vertical: 10,
                                      ),
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              if (_searching) ...[
                                const SizedBox(height: 10),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(4),
                                  child: const LinearProgressIndicator(
                                    minHeight: 3,
                                    backgroundColor: _surfaceElevated,
                                    color: _accentCyan,
                                  ),
                                ),
                              ],
                              if (_searchStatus != null) ...[
                                const SizedBox(height: 8),
                                Text(
                                  _searchStatus!,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: _discovered.isNotEmpty
                                        ? _accentGreen
                                        : const Color(0xFF94A3B8),
                                  ),
                                ),
                              ],
                              if (_discovered.isNotEmpty) ...[
                                const SizedBox(height: 10),
                                ..._discovered.map(
                                  (srv) => Container(
                                    margin: const EdgeInsets.only(bottom: 8),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 10,
                                    ),
                                    decoration: BoxDecoration(
                                      color: _surfaceElevated,
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(color: _borderDark),
                                    ),
                                    child: Row(
                                      children: [
                                        ClipRRect(
                                          borderRadius: BorderRadius.circular(9),
                                          child: Image.asset(
                                            'assets/duoscreen_logo.png',
                                            width: 36,
                                            height: 36,
                                            fit: BoxFit.cover,
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                srv.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                  fontSize: 14,
                                                  fontWeight: FontWeight.bold,
                                                  color: Color(0xFFF1F5F9),
                                                ),
                                              ),
                                              const SizedBox(height: 2),
                                              Row(
                                                children: [
                                                  Text(
                                                    '${srv.host}:${srv.port}',
                                                    style: const TextStyle(
                                                      fontSize: 12,
                                                      color: _accentCyan,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(
                                                      horizontal: 6,
                                                      vertical: 1,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: srv.pinRequired == false
                                                          ? const Color(0xFF064E3B)
                                                          : const Color(0xFF1E293B),
                                                      borderRadius: BorderRadius.circular(6),
                                                    ),
                                                    child: Text(
                                                      srv.pinRequired == false
                                                          ? 'Open'
                                                          : (srv.pinRequired == true
                                                              ? 'PIN'
                                                              : 'LAN'),
                                                      style: TextStyle(
                                                        fontSize: 10,
                                                        fontWeight: FontWeight.w600,
                                                        color: srv.pinRequired == false
                                                            ? _accentGreen
                                                            : _accentAmber,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        FilledButton(
                                          onPressed: () => _connectToDiscovered(srv),
                                          style: FilledButton.styleFrom(
                                            backgroundColor: _accentBlue,
                                            foregroundColor: Colors.white,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 14,
                                              vertical: 10,
                                            ),
                                            shape: RoundedRectangleBorder(
                                              borderRadius: BorderRadius.circular(10),
                                            ),
                                          ),
                                          child: const Text(
                                            'Connect',
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),

                        // QR Scan Primary Action Card
                        Container(
                          padding: const EdgeInsets.all(20),
                          decoration: BoxDecoration(
                            color: _surfaceDark,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: _borderDark),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Text(
                                'Instant QR Pairing',
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFFF1F5F9),
                                ),
                              ),
                              const SizedBox(height: 6),
                              const Text(
                                'Open DuoScreen Server on your Windows PC, click Start Server, and scan the QR code on the same Wi-Fi network.',
                                style: TextStyle(
                                  fontSize: 13,
                                  height: 1.4,
                                  color: Color(0xFF94A3B8),
                                ),
                              ),
                              const SizedBox(height: 16),
                              FilledButton.icon(
                                onPressed: _openQrScanner,
                                icon: const Icon(Icons.qr_code_scanner_rounded),
                                label: const Text(
                                  'Scan Server QR Code',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                style: FilledButton.styleFrom(
                                  backgroundColor: _accentBlue,
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(vertical: 15),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),

                        // Manual Connection Card
                        Container(
                          padding: const EdgeInsets.all(20),
                          decoration: BoxDecoration(
                            color: _surfaceDark,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: _borderDark),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Text(
                                'Manual Connection',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFFF1F5F9),
                                ),
                              ),
                              const SizedBox(height: 14),
                              Row(
                                children: [
                                  Expanded(
                                    flex: 7,
                                    child: TextField(
                                      controller: _hostCtrl,
                                      keyboardType: TextInputType.url,
                                      textInputAction: TextInputAction.next,
                                      decoration: const InputDecoration(
                                        labelText: 'PC IP Address',
                                        hintText: '192.168.1.50',
                                        prefixIcon: Icon(Icons.computer_rounded),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    flex: 3,
                                    child: TextField(
                                      controller: _portCtrl,
                                      keyboardType: TextInputType.number,
                                      textInputAction: TextInputAction.next,
                                      decoration: const InputDecoration(
                                        labelText: 'Port',
                                        hintText: '8765',
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 12),
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: _pinCtrl,
                                      keyboardType: TextInputType.number,
                                      textInputAction: TextInputAction.next,
                                      decoration: const InputDecoration(
                                        labelText: 'Pairing PIN',
                                        hintText: 'Optional',
                                        prefixIcon: Icon(Icons.lock_outline_rounded),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: TextField(
                                      controller: _deviceCtrl,
                                      textInputAction: TextInputAction.done,
                                      onSubmitted: (_) => _connectManually(),
                                      decoration: const InputDecoration(
                                        labelText: 'Device Name',
                                        hintText: 'My Phone',
                                        prefixIcon: Icon(Icons.phone_android_rounded),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              if (_errorText != null) ...[
                                const SizedBox(height: 12),
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF450A0A),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: const Color(0xFF7F1D1D),
                                    ),
                                  ),
                                  child: Text(
                                    _errorText!,
                                    style: const TextStyle(
                                      color: _accentRed,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                              ],
                              const SizedBox(height: 16),
                              OutlinedButton.icon(
                                onPressed: _connectManually,
                                icon: const Icon(Icons.play_arrow_rounded),
                                label: const Text(
                                  'Connect',
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: _accentCyan,
                                  side: const BorderSide(color: Color(0xFF1D4ED8)),
                                  padding: const EdgeInsets.symmetric(vertical: 14),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                        const Text(
                          'Tip: Keep both devices on the same Wi-Fi network and allow TCP port 8765 through Windows Defender Firewall.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

class QrScannerScreen extends StatefulWidget {
  const QrScannerScreen({super.key});

  @override
  State<QrScannerScreen> createState() => _QrScannerScreenState();
}

class _QrScannerScreenState extends State<QrScannerScreen> {
  final MobileScannerController _controller = MobileScannerController(
    detectionSpeed: DetectionSpeed.noDuplicates,
    formats: const [BarcodeFormat.qrCode],
  );
  bool _handled = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_handled) return;
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw != null && raw.trim().isNotEmpty) {
        _handled = true;
        HapticFeedback.mediumImpact();
        Navigator.of(context).pop(raw);
        return;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Scan DuoScreen QR'),
        actions: [
          ValueListenableBuilder<MobileScannerState>(
            valueListenable: _controller,
            builder: (context, state, _) {
              final torch = state.torchState;
              return IconButton(
                onPressed: torch == TorchState.unavailable
                    ? null
                    : () => _controller.toggleTorch(),
                icon: Icon(
                  torch == TorchState.on
                      ? Icons.flash_on_rounded
                      : Icons.flash_off_rounded,
                  color: torch == TorchState.on ? _accentAmber : Colors.white,
                ),
              );
            },
          ),
          ValueListenableBuilder<MobileScannerState>(
            valueListenable: _controller,
            builder: (context, state, _) {
              return IconButton(
                onPressed: () => _controller.switchCamera(),
                icon: Icon(
                  state.cameraDirection == CameraFacing.front
                      ? Icons.camera_front_rounded
                      : Icons.camera_rear_rounded,
                ),
              );
            },
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error, _) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.videocam_off_rounded,
                        size: 48,
                        color: _accentRed,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'Camera unavailable: ${error.errorDetails?.message ?? error.errorCode.name}',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Grant Camera permission in Android Settings or use Manual Connection.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
          // Crisp targeting frame overlay
          IgnorePointer(
            child: Center(
              child: Container(
                width: 248,
                height: 248,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: _accentCyan, width: 3),
                ),
              ),
            ),
          ),
          const Positioned(
            bottom: 40,
            left: 24,
            right: 24,
            child: Text(
              'Point your camera at the QR code in DuoScreen Server',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w500,
                shadows: [Shadow(blurRadius: 8, color: Colors.black)],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class ScreenViewerScreen extends StatefulWidget {
  final ConnectionConfig config;

  const ScreenViewerScreen({super.key, required this.config});

  @override
  State<ScreenViewerScreen> createState() => _ScreenViewerScreenState();
}

class _ScreenViewerScreenState extends State<ScreenViewerScreen> {
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _wsSub;
  Timer? _pingTimer;
  Timer? _statsTimer;

  bool _connecting = true;
  bool _connected = false;
  bool _disposed = false;
  bool _hasFrame = false;
  String? _statusMessage;
  String _serverName = '';

  // Off-tree GPU image decoding pipeline: eliminates ImageCache bloat,
  // 30 FPS widget rebuilds, black frames, and zoom gesture freezes.
  final ValueNotifier<ui.Image?> _frameNotifier = ValueNotifier<ui.Image?>(null);
  final ValueNotifier<String> _hudStatsNotifier = ValueNotifier<String>('');
  final ValueNotifier<double> _zoomScaleNotifier = ValueNotifier<double>(1.0);
  Uint8List? _pendingJpeg;
  bool _decodingFrame = false;

  int _origWidth = 1920;
  int _origHeight = 1080;
  int _framesInWindow = 0;
  double _fps = 0.0;
  int? _rttMs;

  List<MonitorInfo> _monitors = const [];
  int _activeMonitorIndex = 1;
  bool _allowTouch = true;
  int _targetFps = 30;
  int _targetQuality = 85;
  String _scaleLabel = '100% (Native)';

  TouchMode _touchMode = TouchMode.touch;
  bool _hudVisible = true;
  bool _landscapeLocked = false;
  double _lastScrollAccum = 0.0;
  bool _dragActive = false;
  Offset? _lastNormPoint;
  Offset _zoomDoubleTapPos = Offset.zero;
  final TransformationController _zoomController = TransformationController();

  void _updateHudStatsText() {
    final hostLabel = _serverName.isNotEmpty ? _serverName : widget.config.host;
    final rttPart = _rttMs != null ? '  •  ${_rttMs}ms' : '';
    _hudStatsNotifier.value =
        '$hostLabel  •  ${_fps.toStringAsFixed(0)} FPS$rttPart';
  }

  void _onZoomMatrixChanged() {
    final scale = _zoomController.value.getMaxScaleOnAxis();
    if ((scale - _zoomScaleNotifier.value).abs() > 0.02) {
      _zoomScaleNotifier.value = scale;
    }
  }

  @override
  void initState() {
    super.initState();
    _zoomController.addListener(_onZoomMatrixChanged);
    _updateHudStatsText();
    _enterImmersive();
    _connect();
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed) return;
      _fps = _framesInWindow.toDouble();
      _framesInWindow = 0;
      _updateHudStatsText();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _pendingJpeg = null;
    _pingTimer?.cancel();
    _statsTimer?.cancel();
    _disconnectSocket();
    _zoomController.removeListener(_onZoomMatrixChanged);
    _zoomController.dispose();
    final oldImg = _frameNotifier.value;
    _frameNotifier.value = null;
    oldImg?.dispose();
    _frameNotifier.dispose();
    _hudStatsNotifier.dispose();
    _zoomScaleNotifier.dispose();
    _exitImmersive();
    super.dispose();
  }

  Future<void> _enterImmersive() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    try {
      await WakelockPlus.enable();
    } catch (_) {}
  }

  Future<void> _exitImmersive() async {
    await SystemChrome.setPreferredOrientations(const []);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }

  Future<void> _toggleOrientation() async {
    _zoomController.value = Matrix4.identity();
    setState(() => _landscapeLocked = !_landscapeLocked);
    if (_landscapeLocked) {
      await SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations(const []);
    }
  }

  void _disconnectSocket() {
    _wsSub?.cancel();
    _wsSub = null;
    try {
      _channel?.sink.close(ws_status.normalClosure);
    } catch (_) {}
    _channel = null;
  }

  Future<void> _connect() async {
    _pingTimer?.cancel();
    _disconnectSocket();
    if (_disposed) return;

    setState(() {
      _connecting = true;
      _connected = false;
      _statusMessage = 'Connecting to ${widget.config.host}:${widget.config.port}...';
    });

    try {
      final channel = WebSocketChannel.connect(widget.config.toWebSocketUri());
      _channel = channel;
      await channel.ready.timeout(const Duration(seconds: 7));
      if (_disposed) {
        channel.sink.close();
        return;
      }

      setState(() {
        _connecting = false;
        _connected = true;
        _statusMessage = null;
      });

      _wsSub = channel.stream.listen(
        _onMessage,
        onError: (err) => _handleDisconnect('Connection error: $err'),
        onDone: () {
          final reason = channel.closeReason;
          final msg = (reason != null && reason.isNotEmpty)
              ? 'Disconnected: $reason'
              : 'Disconnected from PC server.';
          _handleDisconnect(msg);
        },
        cancelOnError: true,
      );

      _pingTimer = Timer.periodic(const Duration(seconds: 2), (_) => _sendPing());
      _sendPing();
    } on TimeoutException {
      _handleDisconnect(
        'Timed out connecting to ${widget.config.host}:${widget.config.port}. Check Wi-Fi and Windows Firewall.',
      );
    } catch (e) {
      _handleDisconnect('Could not connect: $e');
    }
  }

  void _handleDisconnect(String message) {
    _pingTimer?.cancel();
    if (_disposed || !mounted) return;
    setState(() {
      _connecting = false;
      _connected = false;
      _statusMessage = message;
    });
  }

  void _sendJson(Map<String, dynamic> payload) {
    final ch = _channel;
    if (ch == null || !_connected) return;
    try {
      ch.sink.add(jsonEncode(payload));
    } catch (_) {}
  }

  void _sendPing() {
    _sendJson({
      'type': 'ping',
      't': DateTime.now().millisecondsSinceEpoch,
      if (_rttMs != null) 'lastRttMs': _rttMs,
    });
  }

  void _onMessage(dynamic message) {
    if (message is Uint8List) {
      _handleBinaryFrame(message);
      return;
    }
    if (message is List<int>) {
      _handleBinaryFrame(Uint8List.fromList(message));
      return;
    }
    if (message is String) {
      _handleTextMessage(message);
    }
  }

  void _handleBinaryFrame(Uint8List bytes) {
    Uint8List jpeg;
    // Expect 14-byte header: b"DS" + seq(u32) + origW(u16) + origH(u16) + tsMs(u32)
    if (bytes.length > 14 && bytes[0] == 0x44 && bytes[1] == 0x53) {
      final header = ByteData.sublistView(bytes, 0, 14);
      final seq = header.getUint32(2, Endian.big);
      final origW = header.getUint16(6, Endian.big);
      final origH = header.getUint16(8, Endian.big);
      // Copy payload out of socket buffer so async codec decode is always safe.
      jpeg = Uint8List.fromList(Uint8List.sublistView(bytes, 14));

      // Acknowledge immediately so server never buffers stale frames.
      _sendJson({'type': 'ack', 'seq': seq});

      if (origW > 0 && origH > 0) {
        _origWidth = origW;
        _origHeight = origH;
      }
    } else if (bytes.isNotEmpty) {
      jpeg = Uint8List.fromList(bytes);
    } else {
      return;
    }

    // 1-slot latest-frame mailbox: drops obsolete frames during heavy decode.
    _pendingJpeg = jpeg;
    if (!_decodingFrame) {
      _drainDecodeQueue();
    }
  }

  Future<void> _drainDecodeQueue() async {
    if (_decodingFrame || _disposed) return;
    _decodingFrame = true;
    try {
      while (!_disposed && _pendingJpeg != null) {
        final nextBytes = _pendingJpeg!;
        _pendingJpeg = null;
        ui.Codec? codec;
        try {
          codec = await ui.instantiateImageCodec(nextBytes);
          final frameInfo = await codec.getNextFrame();
          final newImage = frameInfo.image;

          if (_disposed || !mounted) {
            newImage.dispose();
            break;
          }

          final oldImage = _frameNotifier.value;
          _frameNotifier.value = newImage;
          _framesInWindow++;

          if (!_hasFrame) {
            setState(() => _hasFrame = true);
          }

          // Dispose old GPU texture safely after the current frame finishes painting.
          if (oldImage != null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              oldImage.dispose();
            });
          }
        } catch (_) {
          // Ignore a corrupted/truncated JPEG frame without freezing the viewer.
        } finally {
          codec?.dispose();
        }
      }
    } finally {
      _decodingFrame = false;
      if (!_disposed && _pendingJpeg != null) {
        _drainDecodeQueue();
      }
    }
  }

  void _handleTextMessage(String raw) {
    try {
      final data = jsonDecode(raw);
      if (data is! Map<String, dynamic>) return;
      final type = data['type'];
      if (type == 'welcome' || type == 'config') {
        final rawMonitors = data['monitors'];
        final parsedMonitors = <MonitorInfo>[];
        if (rawMonitors is List) {
          for (final item in rawMonitors) {
            if (item is Map<String, dynamic>) {
              parsedMonitors.add(MonitorInfo.fromJson(item));
            }
          }
        }
        if (!mounted) return;
        _serverName = (data['serverName'] ?? _serverName).toString();
        _activeMonitorIndex =
            (data['monitorIndex'] as num?)?.toInt() ?? _activeMonitorIndex;
        _origWidth = (data['monitorWidth'] as num?)?.toInt() ?? _origWidth;
        _origHeight = (data['monitorHeight'] as num?)?.toInt() ?? _origHeight;
        _allowTouch = (data['allowTouch'] as bool?) ?? _allowTouch;
        _targetFps = (data['fps'] as num?)?.toInt() ?? _targetFps;
        _targetQuality = (data['quality'] as num?)?.toInt() ?? _targetQuality;
        if (data['scale'] is String) {
          _scaleLabel = data['scale'] as String;
        }
        if (parsedMonitors.isNotEmpty) {
          _monitors = parsedMonitors;
        }
        _updateHudStatsText();
      } else if (type == 'pong') {
        final sent = data['t'];
        if (sent is num) {
          final now = DateTime.now().millisecondsSinceEpoch;
          _rttMs = math.max(0, now - sent.toInt());
          _updateHudStatsText();
        }
      } else if (type == 'auth_error') {
        _handleDisconnect(
          (data['message'] ?? 'Invalid pairing PIN.').toString(),
        );
      }
    } catch (_) {}
  }

  /// Compute the exact rendered screen rect inside a BoxFit.contain container.
  Rect _computeImageRect(Size containerSize) {
    final imgAspect = _origWidth / math.max(1, _origHeight);
    final boxAspect = containerSize.width / math.max(1, containerSize.height);
    if (imgAspect > boxAspect) {
      final w = containerSize.width;
      final h = w / imgAspect;
      return Rect.fromLTWH(0, (containerSize.height - h) / 2, w, h);
    } else {
      final h = containerSize.height;
      final w = h * imgAspect;
      return Rect.fromLTWH((containerSize.width - w) / 2, 0, w, h);
    }
  }

  Offset? _normalizePoint(Offset localPos, Size containerSize) {
    final rect = _computeImageRect(containerSize);
    if (rect.width <= 0 || rect.height <= 0) return null;
    if (!rect.contains(localPos)) return null;
    return Offset(
      ((localPos.dx - rect.left) / rect.width).clamp(0.0, 1.0),
      ((localPos.dy - rect.top) / rect.height).clamp(0.0, 1.0),
    );
  }

  void _sendPointer(String action, {Offset? norm, int? dy}) {
    if (!_allowTouch || !_connected) return;
    final payload = <String, dynamic>{'type': 'pointer', 'action': action};
    if (norm != null) {
      payload['x'] = double.parse(norm.dx.toStringAsFixed(4));
      payload['y'] = double.parse(norm.dy.toStringAsFixed(4));
    }
    if (dy != null) {
      payload['dy'] = dy;
    }
    _sendJson(payload);
  }

  void _showMonitorSheet() {
    if (_monitors.isEmpty) return;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: _surfaceDark,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Select PC Display',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              ..._monitors.map(
                (m) => ListTile(
                  leading: Icon(
                    m.index == _activeMonitorIndex
                        ? Icons.radio_button_checked
                        : Icons.radio_button_off,
                    color:
                        m.index == _activeMonitorIndex ? _accentCyan : Colors.grey,
                  ),
                  title: Text(m.label),
                  onTap: () {
                    setState(() => _activeMonitorIndex = m.index);
                    _sendJson({'type': 'monitor', 'index': m.index});
                    Navigator.pop(ctx);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showSettingsSheet() {
    int fps = _targetFps;
    int quality = _targetQuality;
    String scale = _scalePresets.contains(_scaleLabel)
        ? _scaleLabel
        : '100% (Native)';

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: _surfaceDark,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          void applyPreset(int nextFps, int nextQ, String nextScale) {
            setSheetState(() {
              fps = nextFps;
              quality = nextQ;
              scale = nextScale;
            });
            _targetFps = nextFps;
            _targetQuality = nextQ;
            _scaleLabel = nextScale;
            _sendJson({
              'type': 'settings',
              'fps': nextFps,
              'quality': nextQ,
              'scale': nextScale,
            });
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Stream Quality & Sharpness',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => applyPreset(30, 90, '100% (Native)'),
                          child: const Text('Ultra Sharp'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => applyPreset(30, 82, '100% (Native)'),
                          child: const Text('Balanced'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => applyPreset(45, 65, 'Max 1280px'),
                          child: const Text('Fast'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Target FPS'),
                      Text(
                        '$fps FPS',
                        style: const TextStyle(
                          color: _accentCyan,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  Slider(
                    value: fps.toDouble(),
                    min: 5,
                    max: 60,
                    divisions: 55,
                    onChanged: (v) => setSheetState(() => fps = v.round()),
                    onChangeEnd: (v) {
                      final next = v.round();
                      _targetFps = next;
                      _sendJson({'type': 'settings', 'fps': next});
                    },
                  ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('JPEG Quality (75%+ = 4:4:4 sharp text)'),
                      Text(
                        '$quality%',
                        style: const TextStyle(
                          color: _accentCyan,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  Slider(
                    value: quality.toDouble(),
                    min: 20,
                    max: 95,
                    divisions: 75,
                    onChanged: (v) => setSheetState(() => quality = v.round()),
                    onChangeEnd: (v) {
                      final next = v.round();
                      _targetQuality = next;
                      _sendJson({'type': 'settings', 'quality': next});
                    },
                  ),
                  const SizedBox(height: 6),
                  DropdownButtonFormField<String>(
                    value: scale,
                    decoration: const InputDecoration(labelText: 'Resolution Cap'),
                    items: _scalePresets
                        .map((s) => DropdownMenuItem(value: s, child: Text(s)))
                        .toList(),
                    onChanged: (v) {
                      if (v == null) return;
                      setSheetState(() => scale = v);
                      _scaleLabel = v;
                      _sendJson({'type': 'settings', 'scale': v});
                    },
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showKeyboardSheet() {
    final actions = <({String label, List<String> combo, IconData icon})>[
      (label: 'Esc', combo: ['esc'], icon: Icons.close_rounded),
      (label: 'Enter', combo: ['enter'], icon: Icons.keyboard_return_rounded),
      (label: 'Space', combo: ['space'], icon: Icons.space_bar_rounded),
      (label: 'Alt+Tab', combo: ['alt', 'tab'], icon: Icons.swap_horiz_rounded),
      (label: 'Win+D', combo: ['win', 'd'], icon: Icons.desktop_windows_rounded),
      (label: 'Ctrl+C', combo: ['ctrl', 'c'], icon: Icons.copy_rounded),
      (label: 'Ctrl+V', combo: ['ctrl', 'v'], icon: Icons.paste_rounded),
      (label: 'Ctrl+Z', combo: ['ctrl', 'z'], icon: Icons.undo_rounded),
      (label: 'Play/Pause', combo: ['playpause'], icon: Icons.play_arrow_rounded),
      (label: 'Vol -', combo: ['volumedown'], icon: Icons.volume_down_rounded),
      (label: 'Vol +', combo: ['volumeup'], icon: Icons.volume_up_rounded),
      (label: 'Mute', combo: ['volumemute'], icon: Icons.volume_off_rounded),
    ];

    showModalBottomSheet<void>(
      context: context,
      backgroundColor: _surfaceDark,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Quick PC Shortcuts',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: actions
                    .map(
                      (a) => ActionChip(
                        avatar: Icon(a.icon, size: 16, color: _accentCyan),
                        label: Text(a.label),
                        backgroundColor: _surfaceElevated,
                        side: const BorderSide(color: _borderDark),
                        onPressed: () {
                          HapticFeedback.selectionClick();
                          _sendJson({'type': 'key', 'combo': a.combo});
                        },
                      ),
                    )
                    .toList(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _handleZoomDoubleTap(Offset focalPoint) {
    final currentScale = _zoomController.value.getMaxScaleOnAxis();
    if (currentScale > 1.2) {
      _zoomController.value = Matrix4.identity();
      return;
    }
    const targetScale = 2.5;
    final dx = -focalPoint.dx * (targetScale - 1.0);
    final dy = -focalPoint.dy * (targetScale - 1.0);
    final matrix = Matrix4.identity()
      ..translate(dx, dy)
      ..scale(targetScale);
    _zoomController.value = matrix;
  }

  Widget _buildStreamSurface(Size size) {
    if (!_hasFrame) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_connecting || _connected) const CircularProgressIndicator(),
            const SizedBox(height: 14),
            Text(
              _statusMessage ??
                  (_connected ? 'Waiting for first frame...' : 'Disconnected'),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 14),
            ),
            if (!_connecting && !_connected) ...[
              const SizedBox(height: 18),
              Wrap(
                spacing: 12,
                children: [
                  FilledButton.icon(
                    onPressed: _connect,
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('Retry'),
                    style: FilledButton.styleFrom(backgroundColor: _accentBlue),
                  ),
                  OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Back'),
                  ),
                ],
              ),
            ],
          ],
        ),
      );
    }

    // RepaintBoundary + ValueListenableBuilder<ui.Image?> ensures video frame updates
    // NEVER rebuild InteractiveViewer or cancel active pinch/zoom gestures.
    final rawFrameView = RepaintBoundary(
      child: SizedBox(
        width: size.width,
        height: size.height,
        child: ValueListenableBuilder<ui.Image?>(
          valueListenable: _frameNotifier,
          builder: (context, img, _) {
            if (img == null) {
              return const SizedBox.shrink();
            }
            return RawImage(
              image: img,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.medium,
              alignment: Alignment.center,
            );
          },
        ),
      ),
    );

    final isZoom = _touchMode == TouchMode.zoom;

    // Keep InteractiveViewer mounted permanently so switching modes is instant & crash-free.
    final viewer = InteractiveViewer(
      transformationController: _zoomController,
      panEnabled: isZoom,
      scaleEnabled: isZoom,
      minScale: 1.0,
      maxScale: 6.0,
      clipBehavior: Clip.hardEdge,
      child: rawFrameView,
    );

    if (isZoom) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTapDown: (d) => _zoomDoubleTapPos = d.localPosition,
        onDoubleTap: () => _handleZoomDoubleTap(_zoomDoubleTapPos),
        child: viewer,
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) {
        final norm = _normalizePoint(details.localPosition, size);
        if (norm != null) {
          _sendPointer('click', norm: norm);
        }
      },
      onDoubleTap: () {},
      onDoubleTapDown: (details) {
        final norm = _normalizePoint(details.localPosition, size);
        if (norm != null) {
          _sendPointer('double_click', norm: norm);
        }
      },
      onLongPressStart: (details) {
        final norm = _normalizePoint(details.localPosition, size);
        if (norm != null) {
          HapticFeedback.mediumImpact();
          _sendPointer('right_click', norm: norm);
        }
      },
      onPanStart: (details) {
        if (_touchMode == TouchMode.scroll) {
          _lastScrollAccum = 0.0;
          return;
        }
        final norm = _normalizePoint(details.localPosition, size);
        if (norm == null) return;
        if (_touchMode == TouchMode.touch) {
          _dragActive = true;
          _lastNormPoint = norm;
          _sendPointer('down', norm: norm);
        } else {
          _sendPointer('move', norm: norm);
        }
      },
      onPanUpdate: (details) {
        if (_touchMode == TouchMode.scroll) {
          _lastScrollAccum += details.delta.dy;
          if (_lastScrollAccum.abs() >= 18) {
            final ticks = (_lastScrollAccum / 18).round();
            _lastScrollAccum -= ticks * 18;
            _sendPointer('scroll', dy: ticks);
          }
          return;
        }
        final norm = _normalizePoint(details.localPosition, size);
        if (norm != null) {
          _lastNormPoint = norm;
          _sendPointer('move', norm: norm);
        }
      },
      onPanEnd: (details) {
        if (_dragActive) {
          _dragActive = false;
          _sendPointer('up', norm: _lastNormPoint);
          _lastNormPoint = null;
        }
      },
      onPanCancel: () {
        if (_dragActive) {
          _dragActive = false;
          _sendPointer('up', norm: _lastNormPoint);
          _lastNormPoint = null;
        }
      },
      child: viewer,
    );
  }

  Widget _buildModeChip(TouchMode mode, IconData icon, String label) {
    final selected = _touchMode == mode;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () {
        setState(() {
          _touchMode = mode;
          if (mode != TouchMode.zoom) {
            _zoomController.value = Matrix4.identity();
          }
        });
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? _accentBlue : const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: Colors.white),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final size = Size(constraints.maxWidth, constraints.maxHeight);
          return Stack(
            fit: StackFit.expand,
            children: [
              _buildStreamSurface(size),

              // Disconnect overlay when frame exists but connection dropped
              if (_hasFrame && !_connected && !_connecting)
                Positioned(
                  top: 64,
                  left: 20,
                  right: 20,
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xE6450A0A),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFDC2626)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.wifi_off_rounded,
                              color: _accentRed, size: 18),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              _statusMessage ?? 'Disconnected',
                              style: const TextStyle(fontSize: 12),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 10),
                          TextButton(
                            onPressed: _connect,
                            child: const Text('Retry'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

              // Collapsible Top HUD Bar
              if (_hudVisible)
                Positioned(
                  top: 12,
                  left: 12,
                  right: 12,
                  child: SafeArea(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xCC0F172A),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0x66334155)),
                      ),
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // Status Dot + Stats
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _connected
                                    ? _accentGreen
                                    : (_connecting ? _accentAmber : _accentRed),
                              ),
                            ),
                            const SizedBox(width: 8),
                            ValueListenableBuilder<String>(
                              valueListenable: _hudStatsNotifier,
                              builder: (context, text, _) => Text(
                                text,
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFFE2E8F0),
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            _buildModeChip(
                              TouchMode.touch,
                              Icons.touch_app_rounded,
                              'Touch',
                            ),
                            const SizedBox(width: 6),
                            _buildModeChip(
                              TouchMode.hover,
                              Icons.mouse_rounded,
                              'Hover',
                            ),
                            const SizedBox(width: 6),
                            _buildModeChip(
                              TouchMode.scroll,
                              Icons.swap_vert_rounded,
                              'Scroll',
                            ),
                            const SizedBox(width: 6),
                            _buildModeChip(
                              TouchMode.zoom,
                              Icons.pinch_rounded,
                              'Zoom',
                            ),
                            const SizedBox(width: 8),
                            IconButton(
                              tooltip: 'Switch Monitor',
                              icon: const Icon(Icons.monitor_rounded, size: 20),
                              onPressed: _showMonitorSheet,
                              visualDensity: VisualDensity.compact,
                            ),
                            IconButton(
                              tooltip: 'Shortcuts',
                              icon: const Icon(Icons.keyboard_rounded, size: 20),
                              onPressed: _showKeyboardSheet,
                              visualDensity: VisualDensity.compact,
                            ),
                            IconButton(
                              tooltip: 'Stream Settings',
                              icon: const Icon(Icons.tune_rounded, size: 20),
                              onPressed: _showSettingsSheet,
                              visualDensity: VisualDensity.compact,
                            ),
                            IconButton(
                              tooltip: 'Rotate Screen',
                              icon: Icon(
                                _landscapeLocked
                                    ? Icons.screen_lock_landscape_rounded
                                    : Icons.screen_rotation_rounded,
                                size: 20,
                                color: _landscapeLocked
                                    ? _accentCyan
                                    : Colors.white,
                              ),
                              onPressed: _toggleOrientation,
                              visualDensity: VisualDensity.compact,
                            ),
                            IconButton(
                              tooltip: 'Disconnect',
                              icon: const Icon(
                                Icons.logout_rounded,
                                size: 20,
                                color: _accentRed,
                              ),
                              onPressed: () => Navigator.of(context).pop(),
                              visualDensity: VisualDensity.compact,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

              // Zoom reset pill (Bottom-Left) shown when zoomed in
              Positioned(
                bottom: 14,
                left: 14,
                child: SafeArea(
                  child: ValueListenableBuilder<double>(
                    valueListenable: _zoomScaleNotifier,
                    builder: (context, scale, _) {
                      if (scale <= 1.05) return const SizedBox.shrink();
                      return Material(
                        color: const Color(0xCC0F172A),
                        borderRadius: BorderRadius.circular(24),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(24),
                          onTap: () {
                            _zoomController.value = Matrix4.identity();
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.zoom_out_map_rounded,
                                  color: _accentCyan,
                                  size: 16,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '${scale.toStringAsFixed(1)}×  Reset',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),

              // Compact HUD Toggle Button (Bottom-Right)
              Positioned(
                bottom: 14,
                right: 14,
                child: SafeArea(
                  child: Material(
                    color: const Color(0xAA0F172A),
                    borderRadius: BorderRadius.circular(24),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(24),
                      onTap: () => setState(() => _hudVisible = !_hudVisible),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _hudVisible
                                  ? Icons.visibility_off_rounded
                                  : Icons.tune_rounded,
                              color: Colors.white,
                              size: 16,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              _hudVisible ? 'Hide Bar' : 'Controls',
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
