// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' as gmaps;
import 'package:latlong2/latlong.dart' as ll;
import '../models/walking_route.dart';
import '../services/native_platform_service.dart';
import '../services/offline_tile_provider.dart';
import '../utils/polyline_decoder.dart';

/// Adaptive Route Map: Renders GoogleMap when online, and automatically
/// falls back to a 100% disk-backed offline OpenStreetMap canvas (via flutter_map)
/// when connectivity is unavailable — making ZERO network calls offline.
class AdaptiveRouteMap extends StatefulWidget {
  final WalkingRoute route;
  final gmaps.CameraPosition initialCameraPosition;
  final void Function(gmaps.GoogleMapController)? onMapCreated;
  final Set<gmaps.Marker> markers;
  final Set<gmaps.Polyline> polylines;
  final Set<gmaps.TileOverlay>? tileOverlays;
  final bool myLocationButtonEnabled;
  final bool zoomControlsEnabled;
  final DeviceNetworkStatus networkStatus;
  final bool enableTileNetworkLoading;
  final String? offlinePackId;

  const AdaptiveRouteMap({
    super.key,
    required this.route,
    required this.initialCameraPosition,
    this.onMapCreated,
    required this.markers,
    required this.polylines,
    this.tileOverlays,
    this.myLocationButtonEnabled = false,
    this.zoomControlsEnabled = true,
    this.networkStatus = DeviceNetworkStatus.wifi,
    this.enableTileNetworkLoading = true,
    this.offlinePackId,
  });

  static String derivePackId(String neighborhood) {
    final slug = neighborhood
        .toLowerCase()
        .trim()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return 'pack_${slug.isEmpty ? 'neighborhood' : slug}_v1';
  }

  @override
  State<AdaptiveRouteMap> createState() => _AdaptiveRouteMapState();
}

class _AdaptiveRouteMapState extends State<AdaptiveRouteMap> {
  bool get _isOffline => widget.networkStatus == DeviceNetworkStatus.offline;
  String? _resolvedTilesDir;

  String get _effectivePackId =>
      widget.offlinePackId ?? AdaptiveRouteMap.derivePackId(widget.route.neighborhood);

  @override
  void initState() {
    super.initState();
    _resolveTilesDir();
  }

  @override
  void didUpdateWidget(covariant AdaptiveRouteMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.offlinePackId != widget.offlinePackId ||
        oldWidget.route.neighborhood != widget.route.neighborhood) {
      _resolveTilesDir();
    }
  }

  Future<void> _resolveTilesDir() async {
    try {
      final dir = await OfflineTileDownloader.resolveTilesDirectory(
        _effectivePackId,
      );
      if (mounted) {
        setState(() => _resolvedTilesDir = dir);
      }
    } catch (_) {}
  }

  final MapController _flutterMapController = MapController();

  @override
  Widget build(BuildContext context) {
    return _buildInteractiveMapCanvas(isOffline: _isOffline);
  }

  /// Builds an interactive street map canvas using flutter_map with Google Routes
  /// polyline + numbered stop pins:
  /// - Online: crisp live street tiles (CARTO Voyager) — never blank beige on restricted keys
  /// - Offline: 100% disk-backed local tile cache (ZERO network calls offline)
  Widget _buildInteractiveMapCanvas({required bool isOffline}) {
    final decodedPoints = PolylineDecoder.decode(widget.route.encodedPolyline);
    final osmPoints = decodedPoints
        .map((p) => ll.LatLng(p.latitude, p.longitude))
        .toList();

    final allPinPoints = <ll.LatLng>[
      ll.LatLng(widget.route.origin.latitude, widget.route.origin.longitude),
      ...widget.route.waypoints.map((w) => ll.LatLng(w.latitude, w.longitude)),
      ll.LatLng(widget.route.destination.latitude, widget.route.destination.longitude),
    ];

    final validPoints = allPinPoints
        .where((p) => p.latitude.abs() > 0.01 && p.longitude.abs() > 0.01)
        .toList();
    final centerLat = validPoints.isNotEmpty
        ? validPoints.map((p) => p.latitude).reduce((a, b) => a + b) / validPoints.length
        : 12.9982;
    final centerLng = validPoints.isNotEmpty
        ? validPoints.map((p) => p.longitude).reduce((a, b) => a + b) / validPoints.length
        : 77.5695;

    final polylinePoints = osmPoints.length >= 2 ? osmPoints : validPoints;

    return Stack(
      children: [
        if (widget.enableTileNetworkLoading)
          FlutterMap(
            mapController: _flutterMapController,
            options: MapOptions(
              initialCenter: ll.LatLng(centerLat, centerLng),
              initialZoom: 15.0,
              minZoom: 11.0,
              maxZoom: 18.0,
            ),
            children: [
              if (isOffline && _resolvedTilesDir != null)
                TileLayer(
                  tileProvider: LocalDiskFlutterMapTileProvider(
                    tilesBasePath: _resolvedTilesDir!,
                  ),
                )
              else if (!isOffline)
                TileLayer(
                  urlTemplate:
                      'https://basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.innovotribe.locallens',
                  maxNativeZoom: 18,
                ),
              // Decoded Google Routes Polyline Layer
              if (polylinePoints.length >= 2)
                PolylineLayer(
                  polylines: [
                    Polyline(
                      points: polylinePoints,
                      color: const Color(0xFF0F766E),
                      strokeWidth: 5.0,
                    ),
                  ],
                ),
              // Numbered Stop Markers Layer
              MarkerLayer(
                markers: [
                  for (int i = 0; i < validPoints.length; i++)
                    Marker(
                      point: validPoints[i],
                      width: 34,
                      height: 34,
                      child: Container(
                        decoration: BoxDecoration(
                          color: i == 0
                              ? Colors.green.shade700
                              : (i == validPoints.length - 1
                                  ? Colors.red.shade700
                                  : const Color(0xFF0F766E)),
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 2.5),
                          boxShadow: const [
                            BoxShadow(
                              color: Colors.black26,
                              blurRadius: 4,
                              offset: Offset(0, 2),
                            ),
                          ],
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          '${i + 1}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          )
        else
          Container(
            color: const Color(0xFFE8ECEF),
            child: Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.map_outlined, size: 48, color: Colors.teal.shade700),
                  const SizedBox(height: 8),
                  Text(
                    isOffline ? 'Offline Route Canvas Active' : 'Interactive Street Map Ready',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.teal.shade900,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${polylinePoints.length} route coordinates loaded',
                    style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                  ),
                ],
              ),
            ),
          ),
        // Zoom controls
        if (widget.zoomControlsEnabled && widget.enableTileNetworkLoading)
          Positioned(
            right: 12,
            bottom: 16,
            child: Column(
              children: [
                Material(
                  color: Colors.white,
                  elevation: 2,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(6)),
                  child: InkWell(
                    onTap: () {
                      final cam = _flutterMapController.camera;
                      _flutterMapController.move(cam.center, (cam.zoom + 1).clamp(11.0, 18.0));
                    },
                    child: const SizedBox(
                      width: 36,
                      height: 36,
                      child: Icon(Icons.add, size: 20, color: Colors.black87),
                    ),
                  ),
                ),
                const Divider(height: 1),
                Material(
                  color: Colors.white,
                  elevation: 2,
                  borderRadius: const BorderRadius.vertical(bottom: Radius.circular(6)),
                  child: InkWell(
                    onTap: () {
                      final cam = _flutterMapController.camera;
                      _flutterMapController.move(cam.center, (cam.zoom - 1).clamp(11.0, 18.0));
                    },
                    child: const SizedBox(
                      width: 36,
                      height: 36,
                      child: Icon(Icons.remove, size: 20, color: Colors.black87),
                    ),
                  ),
                ),
              ],
            ),
          ),
        // Offline Indicator Badge
        if (isOffline)
          Positioned(
            top: 12,
            right: 12,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.black87,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: Colors.teal.shade300, width: 1.5),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.offline_pin, color: Colors.tealAccent, size: 16),
                  SizedBox(width: 6),
                  Text(
                    'Offline Map Active',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
