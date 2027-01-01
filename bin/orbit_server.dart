import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:googleapis_auth/auth_io.dart' as gauth;
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

// ---------------------------------------------------------------------------
// Places (stop IDs must match what the apps use).
// Add the real coordinates for the other blocks here, one line each.
// Each block needs its OWN coordinates (copy from Google Maps: press and hold).
// ---------------------------------------------------------------------------
class Place {
  final String stopId;
  final String name;
  final double latitude;
  final double longitude;
  const Place(this.stopId, this.name, this.latitude, this.longitude);

  Map<String, dynamic> toJson() => {
        'stop_id': stopId,
        'name': name,
        'latitude': latitude,
        'longitude': longitude,
      };
}

const places = <Place>[
  Place('MAIN_GATE', 'Main Gate', 12.9685, 79.1552),
  Place('MENS_HOSTEL', "Men's Hostel", 12.974153, 79.165966),
  // Women's Hostel uses the Men's Hostel location for now.
  Place('WOMENS_HOSTEL', "Women's Hostel", 12.974153, 79.165966),
  // Place('SJT', 'SJT', LAT, LNG),                         // TODO: real coords
  // Place('TT', 'TT', LAT, LNG),                           // TODO: real coords
  // Place('PRP', 'PRP', LAT, LNG),                         // TODO: real coords
  // Place('CDMM', 'CDMM', LAT, LNG),                       // TODO: real coords
  // Place('SMV', 'SMV', LAT, LNG),                         // TODO: real coords
  // Place('MB', 'MB', LAT, LNG),                           // TODO: real coords
  // Place('GDN', 'GDN', LAT, LNG),                         // TODO: real coords
  // Place('CBMR', 'CBMR', LAT, LNG),                       // TODO: real coords
  // Place('GANDHI', 'Gandhi', LAT, LNG),                   // TODO: real coords
  // Place('LIBRARY', 'Library', LAT, LNG),                 // TODO: real coords
  // Place('ANNA_AUD', 'Anna Auditorium', LAT, LNG),        // TODO: real coords
];

final placeById = {for (final p in places) p.stopId: p};

// ---------------------------------------------------------------------------
// Live state
// ---------------------------------------------------------------------------
class Sample {
  final DateTime at;
  final double lat;
  final double lng;
  Sample(this.at, this.lat, this.lng);
}

void _prune(List<Sample> list, Duration keep) {
  final cutoff = DateTime.now().subtract(keep);
  list.removeWhere((s) => s.at.isBefore(cutoff));
}

// Occupancy: a phone counts as on board when, for the last 3 minutes, it stayed
// within 30 m of the shuttle while the shuttle itself moved at least 150 m.
const occWindow = Duration(minutes: 3);
const occRadius = 30.0;
const occMinMove = 150.0;
const occFresh = Duration(seconds: 60);

int? occupancyFor(ShuttleState s) {
  final now = DateTime.now();
  final cutoff = now.subtract(occWindow);
  final recent = s.trail.where((x) => x.at.isAfter(cutoff)).toList();
  if (recent.length < 2) return null;

  final moved = metresBetween(
        recent.first.lat, recent.first.lng, recent.last.lat, recent.last.lng) >=
      occMinMove;

  var fresh = 0;
  var onBoard = 0;
  for (final info in studentInfo.values) {
    if (info.trail.isEmpty) continue;
    if (now.difference(info.trail.last.at) > occFresh) continue;
    fresh++;
    if (!moved) continue;
    final window = info.trail.where((x) => x.at.isAfter(cutoff)).toList();
    if (window.length < 6) continue;
    // Need about 2.5 minutes of data, not just a few seconds.
    if (window.first.at.isAfter(now.subtract(const Duration(seconds: 150)))) {
      continue;
    }
    var together = true;
    for (final x in window) {
      final sh = _shuttleAt(recent, x.at);
      if (sh == null || metresBetween(x.lat, x.lng, sh.lat, sh.lng) > occRadius) {
        together = false;
        break;
      }
    }
    if (together) onBoard++;
  }
  if (fresh == 0) return null;
  return (onBoard / 5).round() * 5;
}

Sample? _shuttleAt(List<Sample> trail, DateTime t) {
  Sample? best;
  var bestGap = const Duration(seconds: 6);
  for (final s in trail) {
    final gap = s.at.difference(t).abs();
    if (gap <= bestGap) {
      best = s;
      bestGap = gap;
    }
  }
  return best;
}

class ShuttleState {
  final String shuttleId;
  String fromName = '';
  String driverName = '';
  String toName = '';
  List<List<double>> geometry = [];
  double? latitude;
  double? longitude;
  double? speed;
  WebSocketChannel? driver;
  final List<Sample> trail = [];
  int? occupancy;

  ShuttleState(this.shuttleId);
}

// What the server knows about each connected student (for nearby alerts).
class StudentInfo {
  String? token; // Firebase push token from the student app
  double? latitude;
  double? longitude;
  final Map<String, DateTime> lastAlert = {}; // shuttleId -> last alert time
  final List<Sample> trail = [];
}

final shuttles = <String, ShuttleState>{};
final students = <WebSocketChannel>{};
final studentInfo = <WebSocketChannel, StudentInfo>{};

void sendTo(WebSocketChannel ws, Map<String, dynamic> msg) {
  try {
    ws.sink.add(jsonEncode(msg));
  } catch (_) {
    students.remove(ws);
  }
}

void broadcast(Map<String, dynamic> msg) {
  for (final s in students.toList()) {
    sendTo(s, msg);
  }
}

// ---------------------------------------------------------------------------
// Road-snapped route from OSRM (falls back to a straight line).
// ---------------------------------------------------------------------------
Future<List<List<double>>> roadRoute(Place from, Place to) async {
  final url = Uri.parse(
      'https://router.project-osrm.org/route/v1/driving/'
      '${from.longitude},${from.latitude};${to.longitude},${to.latitude}'
      '?overview=full&geometries=geojson');
  try {
    final res = await http.get(url).timeout(const Duration(seconds: 8));
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final routes = data['routes'] as List?;
      if (routes != null && routes.isNotEmpty) {
        final coords =
            (routes.first['geometry']['coordinates'] as List).cast<List>();
        return coords
            .map((c) => [(c[1] as num).toDouble(), (c[0] as num).toDouble()])
            .toList();
      }
    }
  } catch (_) {
    // fall through to straight line
  }
  return [
    [from.latitude, from.longitude],
    [to.latitude, to.longitude],
  ];
}

// ---------------------------------------------------------------------------
// Push notifications (Firebase Cloud Messaging, HTTP v1).
// The service account is read from the Render secret file
// /etc/secrets/service-account.json, or from the FCM_SERVICE_ACCOUNT variable.
// ---------------------------------------------------------------------------
gauth.AutoRefreshingAuthClient? _fcmClient;
String? _fcmProjectId;

Future<gauth.AutoRefreshingAuthClient?> _getFcmClient() async {
  if (_fcmClient != null) return _fcmClient;
  try {
    final file = File('/etc/secrets/service-account.json');
    final raw = await file.exists()
        ? await file.readAsString()
        : Platform.environment['FCM_SERVICE_ACCOUNT'];
    if (raw == null || raw.isEmpty) {
      print('FCM: no service account found, alerts are off');
      return null;
    }
    final json = jsonDecode(raw) as Map<String, dynamic>;
    _fcmProjectId = json['project_id'] as String;
    final creds = gauth.ServiceAccountCredentials.fromJson(json);
    _fcmClient = await gauth.clientViaServiceAccount(
      creds,
      ['https://www.googleapis.com/auth/firebase.messaging'],
    );
  } catch (e) {
    print('FCM setup failed: $e');
  }
  return _fcmClient;
}

Future<void> sendPush(String token, String title, String body) async {
  final client = await _getFcmClient();
  if (client == null || _fcmProjectId == null) return;
  try {
    final res = await client.post(
      Uri.parse(
          'https://fcm.googleapis.com/v1/projects/$_fcmProjectId/messages:send'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'message': {
          'token': token,
          'notification': {'title': title, 'body': body},
        },
      }),
    );
    if (res.statusCode != 200) {
      print('FCM ${res.statusCode}: ${res.body}');
    }
  } catch (e) {
    print('FCM send error: $e');
  }
}

// ---------------------------------------------------------------------------
// Nearby alerts: a student within 300 m of a shuttle gets one alert per
// shuttle every 10 minutes.
// ---------------------------------------------------------------------------
const alertRadiusMetres = 300.0;
const alertCooldown = Duration(minutes: 10);

double metresBetween(double lat1, double lng1, double lat2, double lng2) {
  const r = 6371000.0;
  final dLat = (lat2 - lat1) * pi / 180;
  final dLng = (lng2 - lng1) * pi / 180;
  final a = sin(dLat / 2) * sin(dLat / 2) +
      cos(lat1 * pi / 180) * cos(lat2 * pi / 180) * sin(dLng / 2) * sin(dLng / 2);
  return 2 * r * atan2(sqrt(a), sqrt(1 - a));
}

void checkNearby(StudentInfo info) {
  final token = info.token;
  final lat = info.latitude;
  final lng = info.longitude;
  if (token == null || lat == null || lng == null) return;

  for (final s in shuttles.values) {
    if (s.latitude == null || s.longitude == null) continue;
    final d = metresBetween(lat, lng, s.latitude!, s.longitude!);
    if (d > alertRadiusMetres) continue;

    final now = DateTime.now();
    final last = info.lastAlert[s.shuttleId];
    if (last != null && now.difference(last) < alertCooldown) continue;

    info.lastAlert[s.shuttleId] = now;
    sendPush(
      token,
      'Shuttle nearby',
      '${s.shuttleId} is about ${d.round()} m away',
    );
  }
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

/// Students connect here. They get a snapshot of every active shuttle,
/// then live updates. Students may also send their own position:
/// {"type": "me", "token": "<push token>", "latitude": .., "longitude": ..}
Handler studentSocket() {
  return webSocketHandler((WebSocketChannel ws, String? _) {
    students.add(ws);
    studentInfo[ws] = StudentInfo();

    for (final s in shuttles.values) {
      if (s.geometry.isEmpty) continue;
      sendTo(ws, {
        'type': 'route',
        'shuttle_id': s.shuttleId,
        'from_name': s.fromName,
        'driver_name': s.driverName,
        'to_name': s.toName,
        'geometry': s.geometry,
      });
      if (s.latitude != null && s.longitude != null) {
        sendTo(ws, {
          'type': 'gps',
          'shuttle_id': s.shuttleId,
          'latitude': s.latitude,
          'longitude': s.longitude,
          'speed': s.speed ?? 0,
          'occupancy': s.occupancy,
        });
      }
    }

    ws.stream.listen(
      (data) {
        try {
          final m = jsonDecode(data.toString()) as Map<String, dynamic>;
          if (m['type'] != 'me') return;
          final info = studentInfo[ws];
          if (info == null) return;
          if (m['paused'] == true) {
            info.latitude = null;
            info.longitude = null;
            info.trail.clear();
            return;
          }
          info.token = m['token'] as String? ?? info.token;
          info.latitude = (m['latitude'] as num).toDouble();
          info.longitude = (m['longitude'] as num).toDouble();
          info.trail.add(Sample(DateTime.now(), info.latitude!, info.longitude!));
          _prune(info.trail, const Duration(minutes: 6));
          checkNearby(info);
        } catch (_) {
          // ignore malformed packets
        }
      },
      onDone: () {
        students.remove(ws);
        studentInfo.remove(ws);
      },
      onError: (_) {
        students.remove(ws);
        studentInfo.remove(ws);
      },
    );
  });
}

/// Driver connects here: /ws/driver/<shuttleId>?from=<stop_id>&to=<stop_id>
Handler driverSocket(String shuttleId, Map<String, String> query) {
  return webSocketHandler((WebSocketChannel ws, String? _) async {
    // Endpoints are names typed by the driver ("TYPED:" ids) or fixed stops.
    Place? endpoint(String? id, String? typedName) {
      if (id != null && id.startsWith('TYPED:')) {
        final name = (typedName ?? '').trim();
        if (name.isEmpty) return null;
        return Place('TYPED:${name.toLowerCase()}',
            name.length > 40 ? name.substring(0, 40) : name, 0, 0);
      }
      return placeById[id];
    }

    final from = endpoint(query['from'], query['from_name']);
    final to = endpoint(query['to'], query['to_name']);
    if (from == null || to == null || from.stopId == to.stopId) {
      await ws.sink.close(1008, 'invalid route');
      return;
    }

    // Typed names have no coordinates, so draw no road route for them.
    final bothFixed = placeById.containsKey(from.stopId) && placeById.containsKey(to.stopId);
    final geometry = bothFixed
        ? await roadRoute(from, to)
        : [
            [from.latitude, from.longitude],
            [from.latitude, from.longitude],
          ];
    final state = shuttles.putIfAbsent(shuttleId, () => ShuttleState(shuttleId));
    state.fromName = from.name;
    state.driverName = query['name'] ?? '';
    state.toName = to.name;
    state.geometry = geometry;
    state.driver = ws;

    broadcast({
      'type': 'route',
      'shuttle_id': shuttleId,
      'from_name': from.name,
      'driver_name': state.driverName,
      'to_name': to.name,
      'geometry': geometry,
    });

    ws.stream.listen(
      (data) {
        try {
          final m = jsonDecode(data.toString()) as Map<String, dynamic>;
          final lat = (m['latitude'] as num).toDouble();
          final lng = (m['longitude'] as num).toDouble();
          final speed = (m['speed'] as num?)?.toDouble() ?? 0.0;
          state.latitude = lat;
          state.longitude = lng;
          state.speed = speed;
          state.trail.add(Sample(DateTime.now(), lat, lng));
          _prune(state.trail, const Duration(minutes: 6));
          state.occupancy = occupancyFor(state);
          broadcast({
            'type': 'gps',
            'shuttle_id': shuttleId,
            'latitude': lat,
            'longitude': lng,
            'speed': speed,
            'occupancy': state.occupancy,
          });
          // The shuttle moved, so check every student against it.
          for (final info in studentInfo.values) {
            checkNearby(info);
          }
        } catch (_) {
          // ignore malformed packets
        }
      },
      onDone: () => _driverGone(shuttleId, ws),
      onError: (_) => _driverGone(shuttleId, ws),
    );
  });
}

void _driverGone(String shuttleId, WebSocketChannel ws) {
  final state = shuttles[shuttleId];
  if (state == null || !identical(state.driver, ws)) return;
  shuttles.remove(shuttleId);
  broadcast({'type': 'offline', 'shuttle_id': shuttleId});
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
Future<void> main() async {
  final router = Router()
    ..get('/', (Request r) => Response.ok('Orbit server is running'))
    ..get(
        '/destinations',
        (Request r) => Response.ok(
              jsonEncode(places.map((p) => p.toJson()).toList()),
              headers: {'content-type': 'application/json'},
            ))
    ..get('/ws/shuttles', (Request r) => studentSocket()(r))
    ..get('/ws/driver/<id>',
        (Request r, String id) => driverSocket(id, r.url.queryParameters)(r));

  final handler = const Pipeline()
      .addMiddleware(logRequests())
      .addMiddleware(_cors())
      .addHandler(router.call);

  final port = int.parse(Platform.environment['PORT'] ?? '8080');
  final server = await shelf_io.serve(handler, InternetAddress.anyIPv4, port);
  print('Orbit server listening on port ${server.port}');
}

Middleware _cors() {
  return (Handler inner) {
    return (Request request) async {
      if (request.method == 'OPTIONS') {
        return Response.ok('', headers: _corsHeaders);
      }
      final response = await inner(request);
      return response.change(headers: _corsHeaders);
    };
  };
}

const _corsHeaders = {
  'access-control-allow-origin': '*',
  'access-control-allow-methods': 'GET, OPTIONS',
  'access-control-allow-headers': '*',
};
