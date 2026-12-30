import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:http/http.dart' as http;
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:firebase_auth/firebase_auth.dart';
import 'auth_service.dart';
import 'firebase_options.dart';
import 'login_page.dart';
import 'profile_page.dart';
import 'intro_splash.dart';
import 'app_settings.dart';
import 'settings_section.dart';

const backendHttp = 'https://vit-shuttle-backend.onrender.com';
const backendWs = 'wss://vit-shuttle-backend.onrender.com';

// Same map as the student app. No API key needed.
const mapStyle = 'https://tiles.openfreemap.org/styles/liberty';

const ink = Color(0xFF111111);
const lightBackdrop = Color(0xFFEFEFF2);
const liveGreen = Color(0xFF3DD68C);
const connectingAmber = Color(0xFFF5A623);
const dangerRed = Color(0xFFE5484D);
const plateYellow = Color(0xFFF5C400);
const fromHex = '#22A06B';
const toHex = '#E5484D';
const myDotHex = '#2F80ED';

// The only endpoints the driver can choose. Other blocks are not offered here.
const driverStopIds = {'MAIN_GATE', 'MENS_HOSTEL', 'WOMENS_HOSTEL'};

final vitCenter = LatLng(12.9692, 79.1559);

// Used only when the server cannot be reached.
final List<Place> offlinePlaces = [
  Place('MAIN_GATE', 'Main Gate', LatLng(12.9685, 79.1552)),
  Place('MENS_HOSTEL', "Men's Hostel", LatLng(12.974153, 79.165966)),
  Place('WOMENS_HOSTEL', "Women's Hostel", LatLng(12.974153, 79.165966)),
];

// Indian number plate, e.g. TN 23 CK 2001 (spaces optional while typing).
final platePattern = RegExp(r'^([A-Z]{2})\s?(\d{1,2})\s?([A-Z]{1,3})\s?(\d{4})$');

// Returns the formatted plate ("TN 23 CK 2001") or null if it isn't valid.
String? formatPlate(String input) {
  final m = platePattern.firstMatch(input.trim().toUpperCase());
  if (m == null) return null;
  return '${m.group(1)} ${m.group(2)} ${m.group(3)} ${m.group(4)}';
}

// The shuttle ID in the server URL is the plate with no spaces.
String shuttleIdFor(String plate) => plate.replaceAll(' ', '');

double metersBetween(LatLng a, LatLng b) {
  const r = 6371000.0;
  final dLat = (b.latitude - a.latitude) * pi / 180;
  final dLng = (b.longitude - a.longitude) * pi / 180;
  final h = pow(sin(dLat / 2), 2) +
      cos(a.latitude * pi / 180) * cos(b.latitude * pi / 180) * pow(sin(dLng / 2), 2);
  return 2 * r * asin(sqrt(h));
}

String fmtKm(double m) => '${(m / 1000).toStringAsFixed(2)} km';

String fmtDuration(Duration d) {
  String two(int n) => n.toString().padLeft(2, '0');
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  await AppSettings.instance.load();
  runApp(const OrbiterApp());
}

class OrbiterApp extends StatelessWidget {
  const OrbiterApp({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<AppThemeChoice>(
    valueListenable: AppSettings.instance.theme,
    builder: (_, choice, __) => MaterialApp(
      title: 'Orbiter',
      debugShowCheckedModeBanner: false,
      theme: lightThemeFor(choice),
      darkTheme: darkTheme(),
      themeMode: themeModeFor(choice),
      home: const DriverAuthGate(),
    ),
  );
}

// ---------------------------------------------------------------------------
// Sign-in: any Google account, including personal Gmail.
// ---------------------------------------------------------------------------

class DriverAuthGate extends StatelessWidget {
  const DriverAuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: AuthService.instance.changes,
      builder: (context, snap) {
        final user = snap.data ?? FirebaseAuth.instance.currentUser;
        if (user == null) return const LoginPage();
        return DriverHome(onSignOut: () => AuthService.instance.signOut());
      },
    );
  }
}

class Glass extends StatelessWidget {
  const Glass({
    super.key,
    required this.child,
    required this.dark,
    this.padding = EdgeInsets.zero,
    this.radius = 20,
  });

  final Widget child;
  final bool dark;
  final EdgeInsets padding;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final r = BorderRadius.circular(radius);
    return ClipRRect(
      borderRadius: r,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            color: dark
                ? const Color(0xFF111111).withOpacity(0.72)
                : Colors.white.withOpacity(0.80),
            borderRadius: r,
            border: Border.all(
              color: dark
                  ? Colors.white.withOpacity(0.18)
                  : Colors.white.withOpacity(0.85),
            ),
          ),
          child: child,
        ),
      ),
    );
  }
}

class Place {
  final String id;
  final String name;
  final LatLng pos;
  Place(this.id, this.name, this.pos);

  factory Place.fromJson(Map<String, dynamic> j) => Place(
    j['stop_id'] as String,
    j['name'] as String,
    LatLng((j['latitude'] as num).toDouble(), (j['longitude'] as num).toDouble()),
  );
}

// ---------------------------------------------------------------------------
// Driver home
// ---------------------------------------------------------------------------

class DriverHome extends StatefulWidget {
  const DriverHome({super.key, required this.onSignOut});

  final VoidCallback onSignOut;

  @override
  State<DriverHome> createState() => _DriverHomeState();
}

const maxBuildingHeight = 60.0;
const floorHeight = 3.3;

class _BuildingStyle {
  final String color;
  final double height;
  const _BuildingStyle(this.color, this.height);
}

const _ladiesHostel = <String, (int, String)>{
  'A': (7, '#F2D2C9'), 'B': (7, '#F2D2C9'), 'C': (6, '#F2D2C9'),
  'D': (6, '#F2D2C9'), 'E': (12, '#F2D2C9'), 'F': (6, '#F2D2C9'),
  'G': (6, '#F2D2C9'), 'H': (6, '#F2D2C9'), 'J': (6, '#F2D2C9'),
};

const _mensHostel = <String, (int, String)>{
  'A': (3, '#E6C9A8'), 'B': (4, '#E6C9A8'), 'B-annex': (2, '#E0C09D'),
  'C': (4, '#E6C9A8'), 'D': (3, '#E6C9A8'), 'D-annex': (5, '#E0C09D'),
  'E': (4, '#E6C9A8'), 'F': (4, '#E6C9A8'), 'G': (9, '#D9B38C'),
  'H': (8, '#D9B38C'), 'J': (8, '#D9B38C'), 'K': (8, '#D9B38C'),
  'L': (10, '#CFA578'), 'M': (11, '#CFA578'), 'M-annex': (5, '#E0C09D'),
  'N': (11, '#CFA578'), 'N-annex': (5, '#E0C09D'), 'P': (6, '#E6C9A8'),
  'Q': (10, '#CFA578'), 'R': (10, '#CFA578'), 'S': (12, '#C69666'),
  'T': (12, '#C69666'),
};


const _campusTable = <(List<String>, int, String)>[
  // MH S (Abdul Kalam): colour from the original list.
  (['mh s', 'abdul kalam'], 12, '#C69666'),
  // S and T blocks: 17 floors, orange and white.
  (['s block'], 17, '#F2A65A'),
  (['t block'], 17, '#F2A65A'),
  // Academic and admin blocks.
  (['mb', 'dr. mgr block', 'dr mgr block', 'dr. mgr block (mb)', 'dr. mgr'], 5, '#F5F5F0'),
  (['sjt', 'silver jubilee tower', 'silver jubilee tower (sjt)'], 9, '#FFFFFF'),
  (['tt', 'technology tower', 'technology tower (tt)'], 8, '#F0F2F5'),
  (['prp', 'pearl research park', 'perl research park', 'pearl research park (prp)'], 8, '#E8EDF2'),
  (['smv', 'sri m. vishweshwaraiah building', 'sri m vishweshwaraiah building', 'sri m. vishweshwaraiah building (smv)'], 4, '#F5F0E6'),
  (['gdn', 'g.d. naidu block', 'gd naidu block', 'g.d. naidu block (gdn)'], 4, '#E6E2D8'),
  (['cdmm', 'cdmm building'], 4, '#EBE8E0'),
  (['cbmr'], 5, '#F2F0EC'),
  (['mgb', 'gandhi block', 'gandhi block (mgb)'], 5, '#ECE9E2'),
  (['structural engineering lab'], 2, '#D9D6CE'),
  // Library, facilities and landmarks.
  (['periyar evr central library', 'periyar central library', 'periyar library'], 4, '#D6E4F0'),
  (['anna auditorium'], 2, '#C9D6DF'),
  (['sports complex', 'indoor stadium', 'sports complex / indoor stadium'], 2, '#B8D4BE'),
  (['vit health centre', 'health centre', 'health center'], 2, '#F7D6D6'),
  (['food court', 'food court (fc)', 'fc'], 2, '#F2DEC1'),
  // Gates.
  (['main gate (gate 1)', 'main gate', 'main gate uni entrance'], 2, '#9E9E9E'),
  (['gate 1a'], 1, '#9E9E9E'),
  (['gate 2', 'gate 2 (sjt / katpadi side)'], 1, '#9E9E9E'),
  (['gate 3', 'gate 3 (mh side)'], 2, '#9E9E9E'),
  // Ladies hostel extras.
  (['rgt h'], 6, '#F2D2C9'),
  (['lh gh (annex)', 'lh gh annex', 'gh annexe', 'gh annex'], 4, '#EBC4B9'),
  // Aung San Suu Kyi block: ladies hostel, 12 floors.
  (['suu kyi', 'suu kyi block', 'aung san suu kyi', 'aung san suu kyi block'], 12, '#F2D2C9'),
  // LHG block: ladies hostel, last in the list. Floors are an estimate; change here if wrong.
  (['lhg', 'lhg block', 'lh g block', 'lhg block (lh g)'], 8, '#F2D2C9'),
];

bool _nameMatches(String name, String alias) {
  final n = name.toLowerCase();
  final a = alias.toLowerCase();
  if (n == a) return true;
  return a.length >= 8 && n.contains(a);
}

class _DriverHomeState extends State<DriverHome> {
  MapLibreMapController? _map;
  bool _styleReady = false;
  bool _dark = false;
  bool _disposed = false;
  bool _gotFix = false;
  bool _centered = false;
  bool _sharing = true;
  bool _wsOpen = false;
  bool _addingMe = false;
  bool _editing = false; // true while the setup panel is open for a route change

  // Number plate. This also sets the shuttle ID the students see.
  String? _plate;
  bool _editingPlate = false;
  final _plateCtrl = TextEditingController();
  String? _plateError;

  List<Place> _places = List.of(offlinePlaces);
  Place? _from;
  Place? _to;

  LatLng? _me;
  LatLng? _lastPoint;
  DateTime? _lastFixAt;
  double _speed = 0;
  double _accuracy = 0;
  double _distance = 0;
  DateTime? _startedAt;
  String? _fixError;

  Circle? _meCircle;
  Circle? _fromCircle;
  Circle? _toCircle;
  Line? _routeLine;

  StreamSubscription<Position>? _gps;
  WebSocketChannel? _ws;
  Timer? _retry;
  Timer? _ticker;
  final _pending = <String>[];
  DateTime? _lastSentAt;

  Color get _text => _dark ? Colors.white : ink;
  Color get _sub => _dark ? Colors.white70 : Colors.black54;

  bool get _routeChosen =>
      _from != null && _to != null && _from!.id != _to!.id;

  bool get _canShare => _sharing && _routeChosen && _plate != null;

  // True when sharing is on but nothing has been sent to the server for 20 s.
  bool get _sendStalled =>
      _canShare &&
          (_lastSentAt == null ||
              DateTime.now().difference(_lastSentAt!) > const Duration(seconds: 20));

  String get _status {
    if (_fixError != null) return _fixError!;
    if (!_gotFix) return 'Finding your location…';
    if (_plate == null) return 'Enter your number plate';
    if (_from == null || _to == null) return 'Choose From and To to start';
    if (_from!.id == _to!.id) return 'From and To must be different';
    if (!_sharing) return 'Paused';
    if (_wsOpen && _sendStalled) return 'No location sent. Check GPS';
    if (_wsOpen) return 'Live · sharing';
    return 'Connecting…';
  }

  @override
  void initState() {
    super.initState();
    _loadPrefs();
    _loadPlaces();
    _startLocating();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _canShare) setState(() {});
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _ticker?.cancel();
    _gps?.cancel();
    _ws?.sink.close();
    _plateCtrl.dispose();
    super.dispose();
  }

  void _setError(String? e) {
    if (mounted) setState(() => _fixError = e);
  }

  // ---------- Settings and places ----------

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _plate = prefs.getString('plate');
      _dark = prefs.getBool('glassDark') ?? false;
    });
  }

  Future<void> _savePlate() async {
    final formatted = formatPlate(_plateCtrl.text);
    if (formatted == null) {
      setState(() => _plateError = 'Use the format TN 23 CK 2001');
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('plate', formatted);
    if (!mounted) return;
    setState(() {
      _plate = formatted;
      _editingPlate = false;
      _plateError = null;
    });
    _restartSocket();
  }

  Future<void> _toggleDark() async {
    HapticFeedback.selectionClick();
    setState(() => _dark = !_dark);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('glassDark', _dark);
  }

  // Loads only the driver's endpoints from the server; falls back to the built-in list.
  Future<void> _loadPlaces() async {
    try {
      final res = await http
          .get(Uri.parse('$backendHttp/destinations'))
          .timeout(const Duration(seconds: 15));
      final list = jsonDecode(res.body) as List;
      final places = <Place>[
        for (final e in list)
          if (driverStopIds.contains((e as Map<String, dynamic>)['stop_id']))
            Place.fromJson(e),
      ]..sort((a, b) => a.name.compareTo(b.name));
      if (mounted && places.isNotEmpty) {
        setState(() => _places = places);
        return;
      }
    } catch (_) {}
    if (mounted) {
      setState(() => _places = List.of(offlinePlaces)
        ..sort((a, b) => a.name.compareTo(b.name)));
    }
  }

  // ---------- Finding the shuttle's location ----------

  Future<void> _startLocating() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        _setError('Turn on GPS');
        return;
      }
      var p = await Geolocator.checkPermission();
      if (p == LocationPermission.denied) {
        p = await Geolocator.requestPermission();
      }
      if (p == LocationPermission.denied || p == LocationPermission.deniedForever) {
        _setError('Location permission denied');
        return;
      }
      _gps?.cancel();
      _gps = Geolocator.getPositionStream(
        locationSettings: AndroidSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 0,
          intervalDuration: const Duration(seconds: 3),
          foregroundNotificationConfig: const ForegroundNotificationConfig(
            notificationTitle: 'Orbiter Driver',
            notificationText: 'Shuttle location is being shared',
            enableWakeLock: true,
          ),
        ),
      ).listen(_onFix, onError: (_) => _setError('GPS error'));
    } catch (_) {
      _setError('GPS unavailable');
    }
  }

  void _onFix(Position p) {
    if (_disposed) return;
    final point = LatLng(p.latitude, p.longitude);

    // Speed and distance come from the location: how far the shuttle moved
    // between two fixes, divided by the time between them.
    var speed = 0.0;
    final last = _lastPoint;
    final lastAt = _lastFixAt;
    if (last != null && lastAt != null) {
      final d = metersBetween(last, point);
      final dt = p.timestamp.difference(lastAt).inMilliseconds / 1000.0;
      if (dt > 0) speed = d / dt;
      // Standing still, GPS wobbles by a few metres. Treat that as not moving.
      if (speed < 0.8 || d < 3) speed = 0;
      if (_canShare && d >= 3 && d < 200) _distance += d;
    }
    _lastPoint = point;
    _lastFixAt = p.timestamp;

    if (_canShare) _send(point, speed);

    if (mounted) {
      setState(() {
        _me = point;
        _speed = speed;
        _accuracy = p.accuracy;
        _gotFix = true;
        _fixError = null;
      });
    }
    _syncMe();

    if (!_centered && _styleReady) {
      _centered = true;
      _map?.animateCamera(CameraUpdate.newCameraPosition(
        CameraPosition(target: point, zoom: 17, tilt: 45),
      ));
    }
    _maybeConnect();
  }

  // ---------- Sending to the server ----------

  void _maybeConnect() {
    if (_canShare && _ws == null) _openSocket();
  }

  void _openSocket() {
    final from = _from;
    final to = _to;
    final plate = _plate;
    if (_disposed || from == null || to == null || plate == null) return;

    final query = Uri(queryParameters: {
      'from': from.id,
      'to': to.id,
      'plate': plate,
      'name': FirebaseAuth.instance.currentUser?.displayName ?? '',
    }).query;
    final ch = WebSocketChannel.connect(
      Uri.parse('$backendWs/ws/driver/${shuttleIdFor(plate)}?$query'),
    );
    _ws = ch;
    _startedAt ??= DateTime.now();

    ch.ready.then((_) {
      if (_disposed || !identical(ch, _ws)) return;
      _flushPending();
      if (mounted) {
        setState(() {
          _wsOpen = true;
          _fixError = null;
        });
      }
    }).catchError((_) {
      if (mounted) {
        setState(() => _fixError = 'Server refused the trip. Check the plate and route.');
      }
      _onSocketLost(ch);
    });

    ch.stream.listen(
          (_) {},
      onDone: () => _onSocketLost(ch),
      onError: (_) => _onSocketLost(ch),
    );
  }

  void _onSocketLost(WebSocketChannel ch) {
    if (_disposed || !identical(ch, _ws)) return;
    _ws = null;
    if (mounted) setState(() => _wsOpen = false);
    try {
      ch.sink.close();
    } catch (_) {}
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 3), _maybeConnect);
  }

  void _closeSocket() {
    _retry?.cancel();
    final ch = _ws;
    _ws = null;
    _wsOpen = false;
    try {
      ch?.sink.close();
    } catch (_) {}
  }

  void _restartSocket() {
    _closeSocket();
    if (mounted) setState(() {});
    _maybeConnect();
  }

  // Keeps up to 200 positions while offline, and sends them on reconnect.
  void _send(LatLng p, double speed) {
    final msg = jsonEncode({
      'latitude': p.latitude,
      'longitude': p.longitude,
      'speed': speed,
    });
    final ch = _ws;
    if (_wsOpen && ch != null) {
      try {
        ch.sink.add(msg);
        _lastSentAt = DateTime.now();
        return;
      } catch (_) {}
    }
    _pending.add(msg);
    if (_pending.length > 200) _pending.removeAt(0);
  }

  void _flushPending() {
    final ch = _ws;
    if (ch == null) return;
    for (final m in _pending) {
      try {
        ch.sink.add(m);
      } catch (_) {
        break;
      }
    }
    _pending.clear();
  }

  void _pauseSharing() {
    HapticFeedback.mediumImpact();
    _closeSocket();
    _pending.clear();
    setState(() => _sharing = false);
  }

  void _resumeSharing() {
    HapticFeedback.mediumImpact();
    setState(() => _sharing = true);
    _maybeConnect();
  }

  // ---------- Map ----------

  Future<void> _syncMe() async {
    final map = _map;
    final pos = _me;
    if (map == null || !_styleReady || pos == null || _addingMe) return;

    if (_meCircle == null) {
      _addingMe = true;
      try {
        _meCircle = await map.addCircle(CircleOptions(
          geometry: pos,
          circleColor: myDotHex,
          circleRadius: 9,
          circleStrokeColor: '#FFFFFF',
          circleStrokeWidth: 3,
        ));
      } finally {
        _addingMe = false;
      }
    } else {
      await map.updateCircle(_meCircle!, CircleOptions(geometry: pos));
    }
  }

  // The map shows no pins and no route. From and To only show in the setup panel.
  Future<void> _syncFromTo() async {}

  // Campus 3D: coloured building blocks from the OpenStreetMap export in assets/.
  // The base map's own roads stay under the buildings. (A black overlay road layer
  // was removed because it drew on top of the 3D buildings.)
  Future<void> _addCampusLayers() async {
    final map = _map;
    if (map == null) return;

    try {
      final raw = await rootBundle.loadString('assets/campus_buildings.geojson');
      final geo = jsonDecode(raw) as Map<String, dynamic>;
      final features = (geo['features'] as List).cast<Map<String, dynamic>>();
      final bands = <Map<String, dynamic>>[];
      for (final f in features) {
        final props = (f['properties'] as Map?)?.cast<String, dynamic>() ?? <String, dynamic>{};
        final c = _centroidOf(f['geometry']) ?? vitCenter;
        final style = _styleFor(props, c);
        props['col'] = style.color;
        props['h'] = style.height;
        props['b'] = 0;
        f['properties'] = props;
        bands.addAll(_windowBands(f, style.height, c));
      }
      geo['features'] = [...features, ...bands];
      await map.addSource('campus', GeojsonSourceProperties(data: geo));
      await map.addFillExtrusionLayer(
        'campus',
        'campus-3d',
        const FillExtrusionLayerProperties(
          fillExtrusionColor: ['get', 'col'],
          fillExtrusionHeight: ['get', 'h'],
          fillExtrusionBase: ['get', 'b'],
          fillExtrusionOpacity: 1.0,
        ),
      );
    } catch (e) {
      debugPrint('Campus buildings unavailable: $e');
    }
  }

  // Window bands: one dark strip per floor. Each band uses the footprint grown
  // 1.2% so it sits just outside the wall and doesn't flicker against it.
  List<Map<String, dynamic>> _windowBands(Map<String, dynamic> f, double h, LatLng c) {
    final geom = f['geometry'];
    if (geom is! Map || geom['type'] != 'Polygon') return const [];
    final ring = (geom['coordinates'] as List)[0] as List;
    const grow = 1.012;
    final outline = [
      for (final p in ring)
        [
          c.longitude + ((p[0] as num).toDouble() - c.longitude) * grow,
          c.latitude + ((p[1] as num).toDouble() - c.latitude) * grow,
        ],
    ];
    final bands = <Map<String, dynamic>>[];
    for (var i = 0;; i++) {
      final base = i * floorHeight + 0.8;
      final top = i * floorHeight + 2.5;
      if (top > h) break;
      bands.add({
        'type': 'Feature',
        'properties': {'col': '#2E3B4E', 'h': top, 'b': base},
        'geometry': {'type': 'Polygon', 'coordinates': [outline]},
      });
    }
    return bands;
  }

  LatLng? _centroidOf(dynamic geometry) {
    if (geometry is! Map) return null;
    try {
      final coords = geometry['coordinates'];
      final ring = geometry['type'] == 'Polygon'
          ? coords[0] as List
          : (coords[0] as List)[0] as List;
      var sx = 0.0;
      var sy = 0.0;
      var n = 0;
      for (final p in ring) {
        sx += (p[0] as num).toDouble();
        sy += (p[1] as num).toDouble();
        n++;
      }
      if (n == 0) return null;
      return LatLng(sy / n, sx / n);
    } catch (_) {
      return null;
    }
  }

  // Colours and heights come from _campusTable and the hostel tables at the
  // bottom of this file. Anything not listed gets a default look.
  _BuildingStyle _styleFor(Map<String, dynamic> props, LatLng c) {
    final name = (props['name'] as String? ?? '').trim();
    final building = (props['building'] as String? ?? '').toLowerCase();

    // 1. Named academic buildings, landmarks and gates.
    for (final e in _campusTable) {
      if (e.$1.any((alias) => _nameMatches(name, alias))) {
        return _BuildingStyle(e.$3, min(e.$2 * floorHeight, maxBuildingHeight));
      }
    }

    // 2. Hostel blocks: "MH X", "MH X Annex", "LH X", and bare "X Block".
    final mh = RegExp(r'^MH ([A-Z])( Annex| Annexe)?$').firstMatch(name);
    final lh = RegExp(r'^LH ([A-Z])$').firstMatch(name);
    final bare = RegExp(r'^([A-Z]) (Block|Annexe|Annex)$').firstMatch(name);
    if (mh != null) {
      final key = mh.group(2) != null ? '${mh.group(1)}-annex' : mh.group(1)!;
      final spec = _mensHostel[key];
      if (spec != null) {
        return _BuildingStyle(spec.$2, min(spec.$1 * floorHeight, maxBuildingHeight));
      }
    }
    if (lh != null) {
      final spec = _ladiesHostel[lh.group(1)!];
      if (spec != null) {
        return _BuildingStyle(spec.$2, min(spec.$1 * floorHeight, maxBuildingHeight));
      }
    }
    if (bare != null) {
      // Ambiguous names: split by position. Women's hostel is in the south cluster.
      final letter = bare.group(1)!;
      final key = bare.group(2) == 'Block' ? letter : '$letter-annex';
      final isWomens = 'ABCDEFGHIJ'.contains(letter) && c.latitude < 12.9690;
      final spec = isWomens ? _ladiesHostel[letter] : _mensHostel[key];
      if (spec != null) {
        return _BuildingStyle(spec.$2, min(spec.$1 * floorHeight, maxBuildingHeight));
      }
    }

    // 3. Everything else: height from the map data, colour from its type.
    final levels = int.tryParse('${props['building:levels'] ?? ''}');
    final baseH = levels != null
        ? levels * floorHeight
        : (building == 'dormitory' || building == 'residential' ? 18.0 : 9.0);
    final h = min(baseH, maxBuildingHeight);
    const sandal = '#E6C9A0';
    const grey = '#B8BCC6';
    if (const {'retail', 'kiosk', 'commercial', 'shophouse', 'industrial'}.contains(building)) {
      return _BuildingStyle(grey, min(h, 6));
    }
    return _BuildingStyle(sandal, h);
  }


  void _recenter() {
    HapticFeedback.lightImpact();
    _map?.animateCamera(CameraUpdate.newCameraPosition(
      CameraPosition(target: _me ?? vitCenter, zoom: 17, tilt: 45),
    ));
  }

  // ---------- Choosing From and To ----------

  Future<void> _pickPlace({required bool isFrom}) async {
    final chosen = await showModalBottomSheet<Place>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _PlacePicker(places: _places, dark: _dark),
    );
    if (chosen == null || !mounted) return;
    setState(() {
      if (isFrom) {
        _from = chosen;
      } else {
        _to = chosen;
      }
      _distance = 0;
      _startedAt = null;
      _lastPoint = null;
      _lastFixAt = null;
      _fixError = null;
    });
    _syncFromTo();
    _restartSocket();
  }

  Future<void> _signOut() async {
    _gps?.cancel();
    _closeSocket();
    _pending.clear();
    widget.onSignOut();
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: lightBackdrop,
      body: Stack(
        children: [
          MapLibreMap(
            styleString: mapStyle,
            initialCameraPosition: CameraPosition(target: vitCenter, zoom: 17, tilt: 45),
            minMaxZoomPreference: const MinMaxZoomPreference(15, 19),
            onMapCreated: (c) => _map = c,
            onStyleLoadedCallback: () {
              _styleReady = true;
              _addCampusLayers();
              _syncMe();
              _syncFromTo();
            },
          ),

          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Row(
                children: [
                  Expanded(child: _statusPill()),
                  const SizedBox(width: 10),
                  _roundBtn(icon: Icons.my_location, onTap: _recenter),
                  const SizedBox(width: 10),
                  _roundBtn(
                    icon: _dark ? Icons.light_mode : Icons.dark_mode,
                    onTap: _toggleDark,
                  ),
                  const SizedBox(width: 10),
                  _roundBtn(icon: Icons.person, onTap: _openProfile),
                ],
              ),
            ),
          ),

          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: _panel(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _statusPill() {
    final dot = _wsOpen ? liveGreen : (_canShare ? connectingAmber : Colors.grey);
    final acc = _gotFix ? '  ·  ±${_accuracy.round()} m' : '';
    return Glass(
      dark: _dark,
      radius: 20,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              '$_status$acc',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: _text, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  void _openProfile() {
    HapticFeedback.selectionClick();
    final names = [
      if (_from != null) _from!.name,
      if (_to != null) _to!.name,
    ];
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ProfilePage(recentStops: names, onSignOut: _signOut),
      ),
    );
  }

  void _editRoute() {
    HapticFeedback.selectionClick();
    setState(() => _editing = true);
  }

  // The setup panel slides away once the plate and route are set,
  // and a small window takes its place.
  Widget _panel() {
    final compact = _routeChosen && _plate != null && !_editing;
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 450),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, anim) => SlideTransition(
        position: Tween<Offset>(begin: const Offset(0, 1.2), end: Offset.zero).animate(anim),
        child: FadeTransition(opacity: anim, child: child),
      ),
      child: KeyedSubtree(
        key: ValueKey(compact),
        child: compact ? _compactPanel() : _setupPanel(),
      ),
    );
  }

  Widget _compactPanel() {
    final elapsed =
    _startedAt == null ? Duration.zero : DateTime.now().difference(_startedAt!);
    return Glass(
      dark: _dark,
      radius: 22,
      padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: plateYellow,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: ink, width: 1.2),
            ),
            child: Text(
              _plate!,
              style: const TextStyle(color: ink, fontSize: 11, fontWeight: FontWeight.w900, letterSpacing: 1),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${_from!.name} → ${_to!.name}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: _text, fontWeight: FontWeight.w700, fontSize: 13),
                ),
                Text(
                  '${(_speed * 3.6).round()} km/h · ${fmtKm(_distance)} · ${fmtDuration(elapsed)}',
                  style: TextStyle(color: _sub, fontSize: 11),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: _sharing ? 'Pause sharing' : 'Resume sharing',
            icon: Icon(
              _sharing ? Icons.pause_circle_filled : Icons.play_circle_filled,
              color: _sharing ? dangerRed : liveGreen,
            ),
            onPressed: _sharing ? _pauseSharing : _resumeSharing,
          ),
          IconButton(
            tooltip: 'Change route',
            icon: Icon(Icons.edit, color: _sub),
            onPressed: _editRoute,
          ),
        ],
      ),
    );
  }

  Widget _setupPanel() {
    return Glass(
      dark: _dark,
      radius: 28,
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Driver',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: _text)),
              ),
              if (_routeChosen && _plate != null)
                TextButton(
                  onPressed: () => setState(() => _editing = false),
                  child: Text('Done', style: TextStyle(color: _text)),
                ),
            ],
          ),
          const SizedBox(height: 12),
          _plateSection(),
          if (_plate != null) ...[
            const SizedBox(height: 10),
            _stopTile('From', _from, Icons.trip_origin, const Color(0xFF22A06B),
                    () => _pickPlace(isFrom: true)),
            const SizedBox(height: 8),
            _stopTile('To', _to, Icons.flag, const Color(0xFFE5484D),
                    () => _pickPlace(isFrom: false)),
          ],
        ],
      ),
    );
  }

  // Number plate: type it once, then it shows as a yellow plate.
  Widget _plateSection() {
    final showField = _plate == null || _editingPlate;
    if (!showField) {
      return Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                decoration: BoxDecoration(
                  color: plateYellow,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: ink, width: 2),
                ),
                child: Text(
                  _plate!,
                  style: const TextStyle(
                    color: ink,
                    fontSize: 18,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 2,
                  ),
                ),
              ),
            ),
          ),
          TextButton(
            onPressed: () {
              _plateCtrl.text = _plate!;
              setState(() => _editingPlate = true);
            },
            child: Text('Change', style: TextStyle(color: _text)),
          ),
        ],
      );
    }
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _plateCtrl,
            textCapitalization: TextCapitalization.characters,
            style: TextStyle(color: _text, fontWeight: FontWeight.w700, letterSpacing: 1.5),
            decoration: InputDecoration(
              hintText: 'e.g. TN 23 CK 2001',
              hintStyle: TextStyle(
                color: _text.withOpacity(0.35),
                fontWeight: FontWeight.w400,
                fontSize: 13,
                letterSpacing: 1,
              ),
              errorText: _plateError,
              isDense: true,
              filled: true,
              fillColor: _dark ? Colors.white.withOpacity(0.06) : Colors.white.withOpacity(0.6),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none,
              ),
            ),
            onSubmitted: (_) => _savePlate(),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: ink, foregroundColor: Colors.white),
          onPressed: _savePlate,
          child: const Text('Save'),
        ),
      ],
    );
  }

  Widget _stopTile(String label, Place? value, IconData icon, Color color, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: _dark ? Colors.white.withOpacity(0.08) : Colors.white.withOpacity(0.7),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: _dark ? Colors.white12 : Colors.black12),
        ),
        child: Row(
          children: [
            Icon(icon, color: color, size: 20),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: TextStyle(color: _sub, fontSize: 11)),
                  Text(
                    value?.name ?? 'Choose a place',
                    style: TextStyle(
                      color: value == null ? _sub : _text,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right, color: _sub),
          ],
        ),
      ),
    );
  }

  Widget _stat(String label, String value) => Expanded(
    child: Column(
      children: [
        Text(value,
            style: TextStyle(fontWeight: FontWeight.w700, color: _text, fontSize: 15)),
        Text(label, style: TextStyle(color: _sub, fontSize: 11)),
      ],
    ),
  );

  Widget _roundBtn({required IconData icon, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Glass(
        dark: _dark,
        radius: 23,
        child: SizedBox(
          width: 46,
          height: 46,
          child: Icon(icon, color: _text),
        ),
      ),
    );
  }
}

// Bottom sheet to choose a place.
class _PlacePicker extends StatefulWidget {
  const _PlacePicker({required this.places, required this.dark});

  final List<Place> places;
  final bool dark;

  @override
  State<_PlacePicker> createState() => _PlacePickerState();
}

class _PlacePickerState extends State<_PlacePicker> {
  @override
  Widget build(BuildContext context) {
    final text = widget.dark ? Colors.white : ink;
    final sub = widget.dark ? Colors.white54 : Colors.black45;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
        decoration: BoxDecoration(
          color: widget.dark ? const Color(0xFF1A1C21) : Colors.white,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 42,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.black26,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              'Choose destination',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: text),
            ),
            const SizedBox(height: 8),
            for (final p in widget.places)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.place_outlined, color: text),
                title: Text(p.name, style: TextStyle(color: text)),
                onTap: () => Navigator.pop(context, p),
              ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              enabled: false,
              leading: Icon(Icons.more_horiz, color: sub),
              title: Text('Other place (to be named)', style: TextStyle(color: sub)),
            ),
          ],
        ),
      ),
    );
  }
}

