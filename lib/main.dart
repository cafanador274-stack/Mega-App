import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_bluetooth_serial/flutter_bluetooth_serial.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;

// =================== THEME ===================
final kBlue = Colors.blue.shade700;

void main() => runApp(const MyApp());

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    final theme = ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      scaffoldBackgroundColor: Colors.white,
      colorScheme: ColorScheme.fromSeed(seedColor: kBlue),
      textTheme: const TextTheme(
        headlineSmall: TextStyle(fontWeight: FontWeight.bold),
        titleMedium: TextStyle(fontWeight: FontWeight.w600),
      ).apply(
        bodyColor: Colors.blueAccent,
        displayColor: Colors.blueAccent,
      ),
      appBarTheme: AppBarTheme(
        elevation: 0,
        backgroundColor: Colors.white,
        foregroundColor: kBlue,
        centerTitle: true,
        titleTextStyle: TextStyle(
          color: kBlue,
          fontWeight: FontWeight.bold,
          fontSize: 20,
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          foregroundColor: Colors.white,
          backgroundColor: kBlue,
          minimumSize: const Size.fromHeight(52),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          elevation: 0,
        ),
      ),
      cardTheme: CardThemeData(
        color: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: Colors.blue.shade50, width: 1),
        ),
      ),
      sliderTheme: const SliderThemeData(trackHeight: 6),
    );

    return MaterialApp(
      title: 'Mega Home Assistant',
      debugShowCheckedModeBanner: false,
      theme: theme,
      home: const HomeMenu(),
    );
  }
}

// =================== BLUETOOTH MANAGER (solo emparejados + discovery cancelado) ===================
class BtManager {
  BtManager._();
  static final BtManager I = BtManager._();

  BluetoothConnection? _conn;
  bool get isConnected => _conn?.isConnected ?? false;
  String? deviceName;

  // Estado observable
  final distanceCm = ValueNotifier<double?>(null);
  final lux = ValueNotifier<double?>(null);
  final tempC = ValueNotifier<double?>(null);
  final fanLevel = ValueNotifier<int?>(0);      // 0..3
  final ledDuty = ValueNotifier<int?>(0);       // 0..255
  final curtains = ValueNotifier<String?>('--'); // OPEN/CLOSED
  final tvPower = ValueNotifier<bool?>(null);
  final tvVol = ValueNotifier<int?>(null);

  final StringBuffer _rxBuffer = StringBuffer();
  StreamSubscription<BluetoothDiscoveryResult>? _discSub;
  bool _connecting = false;

  // ---------- Permisos + encender BT ----------
  Future<bool> _ensureReady(BuildContext context) async {
    await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
      Permission.microphone,
    ].request();

    // Encender Bluetooth si está apagado
    try {
      final enabled = await FlutterBluetoothSerial.instance.isEnabled;
      if (enabled != true) {
        await FlutterBluetoothSerial.instance.requestEnable();
      }
    } catch (_) {}
    return true;
  }

  // ---------- Lupa: AUTOCONECTAR SOLO A EMPAREJADOS ----------
  Future<void> searchAndConnect(BuildContext context) async {
    if (!await _ensureReady(context)) return;
    if (_connecting) return;
    _connecting = true;

    try {
      if (isConnected) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Ya conectado a ${deviceName ?? "dispositivo"}')),
          );
        }
        return;
      }

      // 1) Solo dispositivos EMPAREJADOS (vinculados en Ajustes → Bluetooth)
      List<BluetoothDevice> bonded = [];
      try {
        bonded = await FlutterBluetoothSerial.instance.getBondedDevices();
      } catch (_) {}

      bool _isHc(BluetoothDevice d) {
        final n = (d.name ?? '').toUpperCase();
        return n.contains('HC-06') || n.contains('HC-05') || n.contains('BT') || n.contains('SERIAL');
      }

      BluetoothDevice? pick;
      if (bonded.isNotEmpty) {
        final hc = bonded.where(_isHc).toList();
        pick = hc.isNotEmpty ? hc.first : bonded.first;
      }

      if (pick == null) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Empareja el HC-06/HC-05 en Ajustes → Bluetooth (PIN 1234) y vuelve a intentar.'),
            ),
          );
        }
        try { await FlutterBluetoothSerial.instance.openSettings(); } catch (_) {}
        return;
      }

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Conectando a ${pick.name ?? pick.address}...')),
        );
      }

      // 2) SIEMPRE cancelar discovery antes de conectar (evita socket failure)
      try { await FlutterBluetoothSerial.instance.cancelDiscovery(); } catch (_) {}

      await _connectTo(context, pick);
    } finally {
      _connecting = false;
    }
  }

  // ---------- Conectar con reintento y onDone ----------
  Future<void> _connectTo(BuildContext context, BluetoothDevice d) async {
    for (int attempt = 1; attempt <= 2; attempt++) {
      try {
        try { await FlutterBluetoothSerial.instance.cancelDiscovery(); } catch (_) {}

        final c = await BluetoothConnection.toAddress(d.address);
        _conn = c;
        deviceName = d.name ?? d.address;

        // Reset estado
        distanceCm.value = null; lux.value = null; tempC.value = null;

        _conn!.input?.listen((data) {
          final chunk = utf8.decode(data, allowMalformed: true);
          _rxBuffer.write(chunk);
          String buf = _rxBuffer.toString();
          int idx;
          while ((idx = buf.indexOf('\n')) != -1) {
            final line = buf.substring(0, idx).trim();
            if (line.isNotEmpty) _handleLine(line);
            buf = buf.substring(idx + 1);
          }
          _rxBuffer..clear()..write(buf);
        }).onDone(() {
          _conn = null; deviceName = null;
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Bluetooth desconectado')),
            );
          }
        });

        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Conectado a ${deviceName!}')),
          );
        }
        // Si tu Mega responde a STATE?
        send('STATE?\n', context);
        return; // éxito

      } catch (e) {
        if (attempt == 1) {
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('No se pudo conectar: $e')),
          );
        }
      }
    }
  }

  // ---------- Parser de líneas ----------
  void _handleLine(String line) {
    String s = line;
    if (s.startsWith('ACK') || s.startsWith('ERR')) return;
    if (s.startsWith('STATE') || s.startsWith('EVT')) {
      final i = s.indexOf(' ');
      if (i != -1) s = s.substring(i + 1).trim();
    }
    final parts = s.split(';');
    for (final p in parts) {
      final eq = p.indexOf('=');
      if (eq == -1) continue;
      final k = p.substring(0, eq).trim().toUpperCase();
      final v = p.substring(eq + 1).trim();

      switch (k) {
        case 'DIST':
          distanceCm.value = double.tryParse(v);
          break;
        case 'LUX':
          lux.value = double.tryParse(v);
          break;
        case 'TEMP':
        case 'TC':
          tempC.value = double.tryParse(v);
          break;
        case 'F':
          fanLevel.value = int.tryParse(v);
          break;
        case 'L':
          ledDuty.value = int.tryParse(v);
          break;
        case 'CURT':
          curtains.value = v.toUpperCase();
          break;
        case 'TV':
          tvPower.value = v.toUpperCase() == 'ON';
          break;
        case 'VOL':
          tvVol.value = int.tryParse(v);
          break;
      }
    }
  }

  // ---------- Desconectar / Enviar ----------
  void disconnect(BuildContext context) {
    _conn?.dispose();
    _conn = null; deviceName = null;
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Desconectado')),
      );
    }
  }

  void send(String line, BuildContext context) {
    if (!isConnected) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No conectado')),
        );
      }
      return;
    }
    _conn!.output.add(Uint8List.fromList(line.codeUnits));
    _conn!.output.allSent;
  }
}

// =================== VOZ (igual que antes) ===================
class VoiceController {
  VoiceController._();
  static final VoiceController I = VoiceController._();

  final stt.SpeechToText _stt = stt.SpeechToText();
  bool _available = false;
  bool _listening = false;

  bool get isListening => _listening;

  Future<void> _ensureInit() async {
    if (_available) return;
    _available = await _stt.initialize(onStatus: (_) {}, onError: (_) {});
  }

  Future<void> start(BuildContext context) async {
    await _ensureInit();
    if (!_available || _listening) return;
    _listening = true;
    await _stt.listen(
      localeId: 'es-CO',
      listenMode: stt.ListenMode.confirmation,
      onResult: (r) {
        final text = (r.recognizedWords).toLowerCase().trim();
        if (text.isNotEmpty) _handle(text, context);
      },
    );
  }

  Future<void> stop() async {
    if (!_listening) return;
    await _stt.stop();
    _listening = false;
  }

  // Mapeo de frases → comandos BT
  void _handle(String phrase, BuildContext context) {
    final bt = BtManager.I;
    String p = _normalize(phrase);

    if (_hasAny(p, ['enciende luces','prende luces','luces cien'])) {
      bt.send('L255\n', context); bt.send('STATE?\n', context);
      _toast(context,'Luces 100%');
    } else if (_hasAny(p, ['apaga luces','luces off'])) {
      bt.send('L0\n', context); bt.send('STATE?\n', context);
      _toast(context,'Luces apagadas');
    } else if (_hasAny(p, ['abre garaje','abrir garaje'])) {
      bt.send('P1\n', context); bt.send('STATE?\n', context);
      _toast(context,'Garaje abriendo');
    } else if (_hasAny(p, ['cierra garaje','cerrar garaje'])) {
      bt.send('P0\n', context); bt.send('STATE?\n', context);
      _toast(context,'Garaje cerrando');
    } else if (_hasAny(p, ['abre cortinas','abrir cortinas'])) {
      bt.send('OPEN\n', context); bt.send('STATE?\n', context);
      _toast(context,'Cortinas abriendo');
    } else if (_hasAny(p, ['cierra cortinas','cerrar cortinas'])) {
      bt.send('CLOSE\n', context); bt.send('STATE?\n', context);
      _toast(context,'Cortinas cerrando');
    } else if (_hasAny(p, ['abre puerta','abrir puerta'])) {
      bt.send('UNLOCK\n', context); bt.send('STATE?\n', context);
      _toast(context,'Puerta abierta');
    } else if (_hasAny(p, ['cierra puerta','cerrar puerta'])) {
      bt.send('LOCK\n', context); bt.send('STATE?\n', context);
      _toast(context,'Puerta cerrada');
    } else if (_hasAny(p, ['enciende el ventilador 1','ventilador uno','ventilador 1'])) {
      bt.send('F1\n', context); bt.send('STATE?\n', context);
      _toast(context,'Ventilador LOW');
    } else if (_hasAny(p, ['enciende el ventilador 2','ventilador dos','ventilador 2'])) {
      bt.send('F2\n', context); bt.send('STATE?\n', context);
      _toast(context,'Ventilador MED');
    } else if (_hasAny(p, ['enciende el ventilador 3','ventilador tres','ventilador 3'])) {
      bt.send('F3\n', context); bt.send('STATE?\n', context);
      _toast(context,'Ventilador HIGH');
    } else if (_hasAny(p, ['apaga ventilador','ventilador off'])) {
      bt.send('F0\n', context); bt.send('STATE?\n', context);
      _toast(context,'Ventilador OFF');
    } else if (_hasAny(p, ['enciende tv','prende tv'])) {
      bt.send('TVPWR\n', context); bt.send('STATE?\n', context);
      _toast(context,'TV encendida');
    } else if (_hasAny(p, ['apaga tv','apagar tv'])) {
      bt.send('TVPWR\n', context); bt.send('STATE?\n', context);
      _toast(context,'TV apagada');
    } else {
      _toast(context,'No entendido: $phrase');
    }
  }

  String _normalize(String s) {
    const from = 'áéíóúüñ';
    const to   = 'aeiouun';
    s = s.toLowerCase();
    for (int i=0;i<from.length;i++){ s = s.replaceAll(from[i], to[i]); }
    return s.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  bool _hasAny(String p, List<String> opts) => opts.any((o)=> p.contains(_normalize(o)));

  void _toast(BuildContext ctx, String msg) {
    if (!ctx.mounted) return;
    ScaffoldMessenger.of(ctx).showSnackBar(SnackBar(content: Text(msg)));
  }
}

// =================== UI HELPERS ===================
class TopBar extends StatelessWidget implements PreferredSizeWidget {
  final String title;
  const TopBar({super.key, required this.title});

  @override
  Widget build(BuildContext context) {
    final bt = BtManager.I;
    final voice = VoiceController.I;
    return AppBar(
      title: Text(title),
      actions: [
        IconButton(
          tooltip: voice.isListening ? 'Detener voz' : 'Comandos por voz',
          onPressed: () async {
            if (voice.isListening) {
              await voice.stop();
            } else {
              await voice.start(context);
            }
          },
          icon: Icon(
            voice.isListening ? Icons.mic : Icons.mic_none,
            color: voice.isListening ? Colors.red : kBlue,
          ),
        ),
        IconButton(
          tooltip: 'Buscar / Conectar',
          onPressed: () => bt.searchAndConnect(context),
          icon: const Icon(Icons.search),
        ),
        if (bt.isConnected)
          IconButton(
            tooltip: 'Desconectar',
            onPressed: () => bt.disconnect(context),
            icon: const Icon(Icons.power_settings_new, color: Colors.red),
          ),
        const SizedBox(width: 4),
      ],
      bottom: PreferredSize(
        preferredSize: const Size.fromHeight(24),
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            bt.isConnected ? 'Conectado: ${bt.deviceName}' : 'Desconectado',
            style: TextStyle(color: bt.isConnected ? kBlue : Colors.redAccent),
          ),
        ),
      ),
    );
  }

  @override
  Size get preferredSize => const Size.fromHeight(72);
}

class BigMenuButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  const BigMenuButton({super.key, required this.icon, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Ink(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.blue.shade50),
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 36, color: kBlue),
              const SizedBox(height: 10),
              Text(label, style: TextStyle(color: kBlue, fontWeight: FontWeight.w600)),
            ],
          ),
        ),
      ),
    );
  }
}

Widget _valuePill(String label, String value) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: Colors.blue.shade50,
      borderRadius: BorderRadius.circular(999),
      border: Border.all(color: Colors.blue.shade100),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('$label: ', style: const TextStyle(fontWeight: FontWeight.w600)),
        Text(value),
      ],
    ),
  );
}

// =================== PANTALLAS ===================

// Home
class HomeMenu extends StatelessWidget {
  const HomeMenu({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: const TopBar(title: 'Mega Home Assistant'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            Text('Selecciona un modo', style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 24),
            Expanded(
              child: GridView.count(
                crossAxisCount: 1,
                mainAxisSpacing: 16,
                childAspectRatio: 2.8,
                children: [
                  BigMenuButton(
                    icon: Icons.tune,
                    label: 'Manual',
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const ManualMenu()),
                    ),
                  ),
                  BigMenuButton(
                    icon: Icons.auto_mode,
                    label: 'Automático',
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const AutomaticoPage()),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// Menú Manual
class ManualMenu extends StatelessWidget {
  const ManualMenu({super.key});

  @override
  Widget build(BuildContext context) {
    final items = <({IconData icon, String label, Widget page})>[
      (icon: Icons.garage_outlined, label: 'Garaje', page: const GarajePage()),
      (icon: Icons.light_mode_outlined, label: 'Luces', page: const LucesPage()),
      (icon: Icons.tv_outlined, label: 'TV', page: const TvPage()),
      (icon: Icons.window_outlined, label: 'Cortinas', page: const CortinasPage()),
      (icon: Icons.shield_outlined, label: 'Seguridad', page: const SeguridadPage()),
      (icon: Icons.toys_outlined, label: 'Ventilador', page: const VentiladorPage()),
    ];

    return Scaffold(
      appBar: const TopBar(title: 'Modo Manual'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: GridView.builder(
          itemCount: items.length,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            mainAxisSpacing: 16,
            crossAxisSpacing: 16,
            childAspectRatio: 1.15,
          ),
          itemBuilder: (context, i) {
            final it = items[i];
            return BigMenuButton(
              icon: it.icon,
              label: it.label,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => it.page),
              ),
            );
          },
        ),
      ),
    );
  }
}

// Automático (tres cards en columna)
class AutomaticoPage extends StatefulWidget {
  const AutomaticoPage({super.key});
  @override
  State<AutomaticoPage> createState() => _AutomaticoPageState();
}

class _AutomaticoPageState extends State<AutomaticoPage> {
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final bt = BtManager.I;
      if (bt.isConnected) {
        bt.send('SENSE?\n', context); // LUX/TEMP/DIST si aplica
      }
    });
  }
  @override
  void dispose() { _timer?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final bt = BtManager.I;
    return Scaffold(
      appBar: const TopBar(title: 'Modo Automático'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: ListView(
          children: [
            _AutoCard(
              title: 'Luces',
              child: ValueListenableBuilder<double?>(
                valueListenable: bt.lux,
                builder: (_, v, __) => Center(
                  child: _valuePill('Lux', v == null ? '--.- lx' : '${v.toStringAsFixed(1)} lx'),
                ),
              ),
            ),
            const SizedBox(height: 12),
            _AutoCard(
              title: 'Ventilador',
              child: ValueListenableBuilder<double?>(
                valueListenable: bt.tempC,
                builder: (_, v, __) => Center(
                  child: _valuePill('Temp', v == null ? '--.- °C' : '${v.toStringAsFixed(1)} °C'),
                ),
              ),
            ),
            const SizedBox(height: 12),
            _AutoCard(
              title: 'Cortinas',
              child: ValueListenableBuilder<double?>(
                valueListenable: bt.lux,
                builder: (_, v, __) => Center(
                  child: _valuePill('Lux', v == null ? '--.- lx' : '${v.toStringAsFixed(1)} lx'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AutoCard extends StatelessWidget {
  final String title;
  final Widget child;
  const _AutoCard({required this.title, required this.child});

  @override
  Widget build(BuildContext context) {
    return Card(
      child: SizedBox(
        height: 120,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              const Spacer(),
              child,
            ],
          ),
        ),
      ),
    );
  }
}

// ====== Páginas de control ======

class GarajePage extends StatefulWidget {
  const GarajePage({super.key});
  @override
  State<GarajePage> createState() => _GarajePageState();
}
class _GarajePageState extends State<GarajePage> {
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 800), (_) {
      final bt = BtManager.I;
      if (bt.isConnected) bt.send('DIST?\n', context);
    });
  }
  @override
  void dispose() { _timer?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final bt = BtManager.I;
    return Scaffold(
      appBar: const TopBar(title: 'Garaje'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Text('Control de puerta', style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 12),
                ValueListenableBuilder<double?>(
                  valueListenable: bt.distanceCm,
                  builder: (_, v, __) => _valuePill('Distancia', v == null ? '-- cm' : '${v?.toStringAsFixed(0)} cm'),
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () { bt.send('P1\n', context); bt.send('STATE?\n', context); },
                        icon: const Icon(Icons.door_front_door_outlined),
                        label: const Text('Abrir'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () { bt.send('P0\n', context); bt.send('STATE?\n', context); },
                        icon: const Icon(Icons.lock_outline),
                        label: const Text('Cerrar'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class LucesPage extends StatefulWidget {
  const LucesPage({super.key});
  @override
  State<LucesPage> createState() => _LucesPageState();
}
class _LucesPageState extends State<LucesPage> {
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (BtManager.I.isConnected) {
        BtManager.I.send('LUX?\n', context);
      }
    });
  }
  @override
  void dispose() { _timer?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final bt = BtManager.I;
    return Scaffold(
      appBar: const TopBar(title: 'Luces'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Text('Brillo', style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ValueListenableBuilder<double?>(
                    valueListenable: bt.lux,
                    builder: (_, v, __) => _valuePill('Lux', v == null ? '--.- lx' : '${v.toStringAsFixed(1)} lx'),
                  ),
                ),
                const SizedBox(height: 12),
                ValueListenableBuilder<int?>(
                  valueListenable: bt.ledDuty,
                  builder: (_, l, __) {
                    final current = (l ?? 0).toDouble();
                    return Column(
                      children: [
                        Slider(
                          value: current,
                          min: 0,
                          max: 255,
                          divisions: 255,
                          label: current.round().toString(),
                          onChanged: (v) {
                            bt.ledDuty.value = v.toInt();
                            bt.send('L${v.toInt()}\n', context);
                          },
                          onChangeEnd: (_) => bt.send('STATE?\n', context),
                        ),
                        const SizedBox(height: 8),
                        Text('${current.toInt()} / 255', style: const TextStyle(color: Colors.black54)),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () { bt.ledDuty.value = 0; bt.send('L0\n', context); bt.send('STATE?\n', context); },
                        child: const Text('Apagar'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () { bt.ledDuty.value = 255; bt.send('L255\n', context); bt.send('STATE?\n', context); },
                        child: const Text('100%'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class TvPage extends StatelessWidget {
  const TvPage({super.key});
  @override
  Widget build(BuildContext context) {
    final bt = BtManager.I;
    return Scaffold(
      appBar: const TopBar(title: 'TV'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Controles básicos', style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () { bt.send('TVPWR\n', context); bt.send('STATE?\n', context); },
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.red,
                    foregroundColor: Colors.white,
                    minimumSize: const Size.fromHeight(52),
                  ),
                  icon: const Icon(Icons.power_settings_new),
                  label: const Text('On/Off'),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () { bt.send('VOL+\n', context); bt.send('STATE?\n', context); },
                        icon: const Icon(Icons.add),
                        label: const Text('Vol +'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () { bt.send('CH+\n', context); bt.send('STATE?\n', context); },
                        icon: const Icon(Icons.arrow_upward),
                        label: const Text('CH +'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () { bt.send('VOL-\n', context); bt.send('STATE?\n', context); },
                        icon: const Icon(Icons.remove),
                        label: const Text('Vol -'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () { bt.send('CH-\n', context); bt.send('STATE?\n', context); },
                        icon: const Icon(Icons.arrow_downward),
                        label: const Text('CH -'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class CortinasPage extends StatefulWidget {
  const CortinasPage({super.key});
  @override
  State<CortinasPage> createState() => _CortinasPageState();
}
class _CortinasPageState extends State<CortinasPage> {
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (BtManager.I.isConnected) BtManager.I.send('LUX?\n', context);
    });
  }
  @override
  void dispose() { _timer?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final bt = BtManager.I;
    return Scaffold(
      appBar: const TopBar(title: 'Cortinas'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Text('Control de cortinas', style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ValueListenableBuilder<double?>(
                    valueListenable: bt.lux,
                    builder: (_, v, __) => _valuePill('Lux', v == null ? '--.- lx' : '${v.toStringAsFixed(1)} lx'),
                  ),
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () { bt.send('OPEN\n', context); bt.send('STATE?\n', context); },
                        icon: const Icon(Icons.keyboard_double_arrow_up),
                        label: const Text('Abrir'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: () { bt.send('CLOSE\n', context); bt.send('STATE?\n', context); },
                        icon: const Icon(Icons.keyboard_double_arrow_down),
                        label: const Text('Cerrar'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ValueListenableBuilder<String?>(
                    valueListenable: bt.curtains,
                    builder: (_, v, __) => Text('Estado: ${v ?? '--'}', style: const TextStyle(color: Colors.black54)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class SeguridadPage extends StatelessWidget {
  const SeguridadPage({super.key});
  @override
  Widget build(BuildContext context) {
    final bt = BtManager.I;
    return Scaffold(
      appBar: const TopBar(title: 'Seguridad'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Text('Alarma / Cerradura', style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    FilledButton.icon(
                      onPressed: () { bt.send('ALARM_ON\n', context); bt.send('STATE?\n', context); },
                      icon: const Icon(Icons.report_gmailerrorred_outlined),
                      label: const Text('Alarma ON'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () { bt.send('ALARM_OFF\n', context); bt.send('STATE?\n', context); },
                      icon: const Icon(Icons.shield_moon_outlined),
                      label: const Text('Alarma OFF'),
                    ),
                    FilledButton.icon(
                      onPressed: () { bt.send('LOCK\n', context); bt.send('STATE?\n', context); },
                      icon: const Icon(Icons.lock_outline),
                      label: const Text('Cerrar puerta'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () { bt.send('UNLOCK\n', context); bt.send('STATE?\n', context); },
                      icon: const Icon(Icons.lock_open_outlined),
                      label: const Text('Abrir puerta'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Text('(* Ajusta en el Mega los comandos si usas otros nombres)'),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class VentiladorPage extends StatefulWidget {
  const VentiladorPage({super.key});
  @override
  State<VentiladorPage> createState() => _VentiladorPageState();
}
class _VentiladorPageState extends State<VentiladorPage> {
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (BtManager.I.isConnected) BtManager.I.send('TEMP?\n', context);
    });
  }
  @override
  void dispose() { _timer?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    final bt = BtManager.I;
    return Scaffold(
      appBar: const TopBar(title: 'Ventilador'),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Velocidad', style: Theme.of(context).textTheme.headlineSmall),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ValueListenableBuilder<double?>(
                    valueListenable: bt.tempC,
                    builder: (_, v, __) => _valuePill('Temp', v == null ? '--.- °C' : '${v.toStringAsFixed(1)} °C'),
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ValueListenableBuilder<int?>(
                    valueListenable: bt.fanLevel,
                    builder: (_, f, __) {
                      final s = switch (f ?? 0) { 0 => 'OFF', 1 => 'LOW', 2 => 'MED', 3 => 'HIGH', _ => '--' };
                      return _valuePill('Nivel', s);
                    },
                  ),
                ),
                const SizedBox(height: 16),
                ElevatedButton.icon(
                  onPressed: () { bt.send('F0\n', context); bt.send('STATE?\n', context); },
                  icon: const Icon(Icons.power_settings_new),
                  label: const Text('OFF'),
                ),
                const SizedBox(height: 10),
                ElevatedButton.icon(
                  onPressed: () { bt.send('F1\n', context); bt.send('STATE?\n', context); },
                  icon: const Icon(Icons.filter_1),
                  label: const Text('LOW'),
                ),
                const SizedBox(height: 10),
                ElevatedButton.icon(
                  onPressed: () { bt.send('F2\n', context); bt.send('STATE?\n', context); },
                  icon: const Icon(Icons.filter_2),
                  label: const Text('MED'),
                ),
                const SizedBox(height: 10),
                ElevatedButton.icon(
                  onPressed: () { bt.send('F3\n', context); bt.send('STATE?\n', context); },
                  icon: const Icon(Icons.filter_3),
                  label: const Text('HIGH'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
