import 'dart:convert';
import 'dart:io';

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
  // Place('WOMENS_HOSTEL', "Women's Hostel", LAT, LNG),   // TODO: real coords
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
class ShuttleState {
  final String shuttleId;
  String fromName = '';
  String toName = '';
  List<List<double>> geometry = [];
  double? latitude;
  double? longitude;
  double? speed;
  WebSocketChannel? driver;

  ShuttleState(this.shuttleId);
}

final shuttles = <String, ShuttleState>{};
final students = <WebSocketChannel>{};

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
// Handlers
// ---------------------------------------------------------------------------

/// Students connect here. They get a snapshot of every active shuttle,
/// then live updates.
Handler studentSocket() {
  return webSocketHandler((WebSocketChannel ws, String? _) {
    students.add(ws);
    for (final s in shuttles.values) {
      if (s.geometry.isEmpty) continue;
      sendTo(ws, {
        'type': 'route',
        'shuttle_id': s.shuttleId,
        'from_name': s.fromName,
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
        });
      }
    }
    ws.stream.listen(
      (_) {},
      onDone: () => students.remove(ws),
      onError: (_) => students.remove(ws),
    );
  });
}

/// Driver connects here: /ws/driver/<shuttleId>?from=<stop_id>&to=<stop_id>
Handler driverSocket(String shuttleId, Map<String, String> query) {
  return webSocketHandler((WebSocketChannel ws, String? _) async {
    final from = placeById[query['from']];
    final to = placeById[query['to']];
    if (from == null || to == null || from.stopId == to.stopId) {
      await ws.sink.close(1008, 'invalid route');
      return;
    }

    final geometry = await roadRoute(from, to);
    final state = shuttles.putIfAbsent(shuttleId, () => ShuttleState(shuttleId));
    state.fromName = from.name;
    state.toName = to.name;
    state.geometry = geometry;
    state.driver = ws;

    broadcast({
      'type': 'route',
      'shuttle_id': shuttleId,
      'from_name': from.name,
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
          broadcast({
            'type': 'gps',
            'shuttle_id': shuttleId,
            'latitude': lat,
            'longitude': lng,
            'speed': speed,
          });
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
