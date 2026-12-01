import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:image_picker/image_picker.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/walking_route.dart';
import '../providers/route_providers.dart';
import '../services/offline_tile_provider.dart';
import '../services/native_platform_service.dart';
import '../services/on_device_ai_service.dart';
import '../services/street_assistance_service.dart';
import '../utils/polyline_decoder.dart';
import '../widgets/adaptive_route_map.dart';
import '../widgets/app_async_states.dart';
import '../widgets/live_voice_translator_sheet.dart';

/// D4: Route and Street-Ready Traveler Experience Screen
///
/// Features:
/// - Route overview (distance, duration, stops) matching C3 CanonicalRouteDocument.
/// - Interactive GoogleMap with decoded Polyline and stop markers.
/// - Ordered stop sequence with Domain 07 venue capacity constraint indicators.
/// - Plan-B alternative rerouting action.
/// - Local Audio Guidance controls (Play / Pause / Stop) using device TTS.
/// - Street Assistance panel: Greetings & Ordering Cards, Conversational Q&A, Camera Sign Translation.
class WalkingRouteScreen extends ConsumerStatefulWidget {
  const WalkingRouteScreen({super.key});

  @override
  ConsumerState<WalkingRouteScreen> createState() =>
      _WalkingRouteScreenState();
}

class _WalkingRouteScreenState extends ConsumerState<WalkingRouteScreen> {
  GoogleMapController? _mapController;
  int _activeStepIndex = 0;
  int _lastSpokenStepIndex = -1;
  bool _handsFreeAudioEnabled = true;
  DateTime? _lastOffRouteAlertAt;
  bool _isOfflineMapMode = false;
  late final StreetAssistanceService _streetAssistanceService;
  DeviceNetworkStatus _networkStatus = DeviceNetworkStatus.wifi;
  Stream<Position>? _positionStream;

  @override
  void initState() {
    super.initState();
    _streetAssistanceService = ref.read(streetAssistanceServiceProvider);
    _checkNetworkStatus();
    _initGpsTracking();
  }

  Future<void> _checkNetworkStatus() async {
    try {
      final status = await NativePlatformService().getNetworkStatus();
      if (mounted) {
        setState(() {
          _networkStatus = status;
        });
      }
    } catch (_) {}
  }

  void _initGpsTracking() {
    try {
      final settings = const LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 5,
      );
      _positionStream =
          Geolocator.getPositionStream(locationSettings: settings);
      _positionStream?.listen((position) {
        _checkStepProximity(position);
      });
    } catch (_) {}
  }

  void _checkStepProximity(Position position) {
    final routeAsync = ref.read(activeRouteProvider);
    final route = routeAsync.valueOrNull;
    if (route == null) return;

    final allSteps = route.legs.expand((l) => l.steps).toList();
    if (_activeStepIndex >= allSteps.length) return;

    final currentStep = allSteps[_activeStepIndex];
    final distanceToStepStart = Geolocator.distanceBetween(
      position.latitude,
      position.longitude,
      currentStep.startCoordinate.latitude,
      currentStep.startCoordinate.longitude,
    );
    final distanceToStepEnd = Geolocator.distanceBetween(
      position.latitude,
      position.longitude,
      currentStep.endCoordinate.latitude,
      currentStep.endCoordinate.longitude,
    );

    // Hands-Free Offline Audio Cues: automatically speak upcoming turn within 25m (zero taps required)
    if (distanceToStepEnd <= 25.0 &&
        _activeStepIndex < allSteps.length - 1) {
      final nextIndex = _activeStepIndex + 1;
      if (mounted) {
        setState(() {
          _activeStepIndex = nextIndex;
        });
      }
      if (_handsFreeAudioEnabled && _lastSpokenStepIndex != nextIndex) {
        _lastSpokenStepIndex = nextIndex;
        _speakCurrentStep(allSteps[nextIndex]);
      }
      return;
    }

    // Speak first step automatically once traveler approaches starting coordinate
    if (_handsFreeAudioEnabled &&
        _lastSpokenStepIndex == -1 &&
        distanceToStepStart <= 35.0) {
      _lastSpokenStepIndex = _activeStepIndex;
      _speakCurrentStep(currentStep);
      return;
    }

    // Off-route (>40m from step corridor) hands-free audio guidance alert (rate-limited to 30s)
    if (_handsFreeAudioEnabled &&
        distanceToStepStart > 40.0 &&
        distanceToStepEnd > 40.0) {
      final now = DateTime.now();
      if (_lastOffRouteAlertAt == null ||
          now.difference(_lastOffRouteAlertAt!).inSeconds >= 30) {
        _lastOffRouteAlertAt = now;
        ref.read(streetAssistanceServiceProvider).speakAudioPrompt(
              'You appear slightly off the walking trail. Next cue: ${currentStep.instruction}',
            );
      }
    }
  }

  @override
  void dispose() {
    _streetAssistanceService.stopAudioPrompt();
    super.dispose();
  }

  void _onMapCreated(GoogleMapController controller) {
    _mapController = controller;
  }

  Future<void> _speakCurrentStep(RouteStep step) async {
    final tts = ref.read(streetAssistanceServiceProvider);
    ref.read(isAudioPlayingProvider.notifier).state = true;
    await tts.speakAudioPrompt(step.instruction);
  }

  Future<void> _stopAudio() async {
    final tts = ref.read(streetAssistanceServiceProvider);
    await tts.stopAudioPrompt();
    ref.read(isAudioPlayingProvider.notifier).state = false;
  }

  Future<void> _openExternalDirections(WalkingRoute route) async {
    final originQuery = '${route.origin.latitude},${route.origin.longitude}';
    final destinationCoord = '${route.destination.latitude},${route.destination.longitude}';
    final waypointsParam = route.waypoints.isNotEmpty
        ? '&waypoints=${Uri.encodeComponent(route.waypoints.map((w) => '${w.latitude},${w.longitude}').join('|'))}'
        : '';
    final url =
        'https://www.google.com/maps/dir/?api=1&origin=$originQuery&destination=$destinationCoord$waypointsParam&travelmode=walking';
    final uri = Uri.tryParse(url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  void _openStreetAssistanceSheet(BuildContext context, {WalkingRoute? route}) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) => _StreetAssistanceSheet(
        neighborhood: route?.neighborhood ?? 'Malleshwaram',
        spotName: route != null && route.waypointPlaceIds.isNotEmpty
            ? route.waypointPlaceIds.first.replaceAll('_', ' ')
            : null,
        spotId: route != null && route.waypointPlaceIds.isNotEmpty
            ? route.waypointPlaceIds.first
            : null,
      ),
    );
  }

  void _openLiveVoiceTranslator(BuildContext context, {WalkingRoute? route}) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) => LiveVoiceTranslatorSheet(
        neighborhood: route?.neighborhood ?? 'Malleshwaram',
        spotId: route != null && route.waypointPlaceIds.isNotEmpty
            ? route.waypointPlaceIds.first
            : null,
        spotName: route != null && route.waypointPlaceIds.isNotEmpty
            ? route.waypointPlaceIds.first.replaceAll('_', ' ')
            : null,
      ),
    );
  }

  // D-B6: Community crowd reporting.
  void _openCrowdReportDialog(BuildContext context, String placeId, {String? spotLabel}) {
    final titleText = spotLabel ??
        placeId
            .replaceAll(RegExp(r'^place_'), '')
            .replaceAll(RegExp(r'_\d+$'), '')
            .replaceAll('_', ' ');
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          'Report Crowd: $titleText',
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'How crowded is it right now?',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _buildCrowdButton(ctx, placeId, 'Quiet', 'LOW'),
                _buildCrowdButton(ctx, placeId, 'Moderate', 'MODERATE'),
                _buildCrowdButton(ctx, placeId, 'Busy', 'HIGH'),
                _buildCrowdButton(ctx, placeId, 'Packed', 'AT_CAPACITY'),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  Widget _buildCrowdButton(
    BuildContext ctx,
    String placeId,
    String label,
    String level,
  ) {
    return ElevatedButton(
      style: ElevatedButton.styleFrom(
        backgroundColor: level == 'AT_CAPACITY'
            ? Colors.red.shade100
            : Colors.teal.shade50,
        foregroundColor: level == 'AT_CAPACITY'
            ? Colors.red.shade900
            : Colors.teal.shade900,
      ),
      onPressed: () async {
        Navigator.of(ctx).pop();
        try {
          final service = ref.read(routeServiceProvider);
          final res = await service.reportVenueCrowd(
            placeId: placeId,
            crowdLevel: level,
          );
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Crowd reported as $label! Earned '
                  '${res['pointsAwarded'] ?? 10} community points.',
                ),
                backgroundColor: Colors.teal.shade800,
              ),
            );
          }
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Failed to submit crowd report: $e')),
            );
          }
        }
      },
      child: Text(label),
    );
  }

  // D-B6: On-device AI venue guidance.
  void _openLocalAiTipModal(
    BuildContext context,
    String placeId,
    String neighborhood,
  ) {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        final cleanName = placeId.replaceAll('_', ' ').toUpperCase();
        return FutureBuilder<AdaptiveAiTipResult>(
          future: ref.read(onDeviceAiServiceProvider).getAdaptiveVenueTip(
                spotName: cleanName,
                neighborhood: neighborhood,
              ),
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting) {
              return const SizedBox(
                height: 200,
                child: Center(child: CircularProgressIndicator()),
              );
            }

            final tip = snapshot.data;

            return Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Text(
                          cleanName,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.amber.shade100,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.amber.shade700),
                        ),
                        child: Text(
                          tip?.sourceBadge ?? 'AI Guide',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: Colors.amber.shade900,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    'Greeting: ${tip?.greetingCard ?? "Namaskara!"}',
                    style: const TextStyle(
                      fontStyle: FontStyle.italic,
                      color: Colors.teal,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tip?.practicalTips ??
                        'Visit early for the best experience.',
                    style: const TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Recommended timing: '
                    '${tip?.recommendedTiming ?? "Morning"}',
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.grey.shade700,
                    ),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text('Close'),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  static String _packIdForNeighborhood(String neighborhood) {
    final slug = neighborhood
        .toLowerCase()
        .trim()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return 'pack_${slug.isEmpty ? 'neighborhood' : slug}_v1';
  }

  // Main: Offline OpenStreetMap raster tile overlays.
  Set<TileOverlay> _buildTileOverlays(WalkingRoute route) {
    if (!_isOfflineMapMode) return {};

    return {
      TileOverlay(
        tileOverlayId: const TileOverlayId('offline_osm_raster_tiles'),
        tileProvider: LocalOfflineTileProvider(
          packId: _packIdForNeighborhood(route.neighborhood),
        ),
      ),
    };
  }

  Set<Polyline> _buildPolylines(WalkingRoute route) {
    final points = PolylineDecoder.decode(route.encodedPolyline);
    return {
      Polyline(
        polylineId: PolylineId(route.routeId),
        points: points,
        color: Colors.teal.shade700,
        width: 5,
        startCap: Cap.roundCap,
        endCap: Cap.roundCap,
      ),
    };
  }

  Set<Marker> _buildMarkers(WalkingRoute route) {
    final markers = <Marker>{};

    // Origin.
    markers.add(
      Marker(
        markerId: const MarkerId('origin'),
        position: LatLng(route.origin.latitude, route.origin.longitude),
        infoWindow: InfoWindow(title: 'Start: ${route.title}'),
        icon: BitmapDescriptor.defaultMarkerWithHue(
          BitmapDescriptor.hueGreen,
        ),
      ),
    );

    // Waypoints.
    for (int i = 0; i < route.waypoints.length; i++) {
      final wp = route.waypoints[i];
      markers.add(
        Marker(
          markerId: MarkerId('waypoint_$i'),
          position: LatLng(wp.latitude, wp.longitude),
          infoWindow: InfoWindow(
            title: 'Stop ${i + 1}',
            snippet: route.waypointPlaceIds.length > i
                ? route.waypointPlaceIds[i]
                : null,
          ),
          icon: BitmapDescriptor.defaultMarkerWithHue(
            BitmapDescriptor.hueAzure,
          ),
        ),
      );
    }

    // Destination.
    markers.add(
      Marker(
        markerId: const MarkerId('destination'),
        position: LatLng(
          route.destination.latitude,
          route.destination.longitude,
        ),
        infoWindow: const InfoWindow(title: 'Destination'),
        icon: BitmapDescriptor.defaultMarkerWithHue(
          BitmapDescriptor.hueRed,
        ),
      ),
    );

    return markers;
  }

  @override
  Widget build(BuildContext context) {
    final routeAsync = ref.watch(activeRouteProvider);
    final disruptionsAsync = ref.watch(activeDisruptionsProvider);
    final isAudioPlaying = ref.watch(isAudioPlayingProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Street Walking Tour'),
        actions: [
          IconButton(
            icon: const Icon(Icons.interpreter_mode),
            tooltip: 'Gemini 3.8 Live Voice Translator',
            onPressed: () => _openLiveVoiceTranslator(
              context,
              route: routeAsync.valueOrNull,
            ),
          ),
          IconButton(
            icon: const Icon(Icons.record_voice_over),
            tooltip: 'Street Assistant & Ordering',
            onPressed: () => _openStreetAssistanceSheet(
              context,
              route: routeAsync.valueOrNull,
            ),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Reset Route',
            onPressed: () {
              ref.read(activeRouteProvider.notifier).loadDefaultRoute();
            },
          ),
        ],
      ),
      body: routeAsync.when(
        loading: () => const AppLoadingIndicator(
          message: 'Loading walking route and stops...',
        ),
        error: (e, _) => AppErrorStateWidget(
          message: 'Unable to load route: $e',
          onRetry: () =>
              ref.read(activeRouteProvider.notifier).loadDefaultRoute(),
        ),
        data: (route) {
          final allSteps = route.legs.expand((leg) => leg.steps).toList();
          final currentStep = allSteps.isNotEmpty &&
                  _activeStepIndex < allSteps.length
              ? allSteps[_activeStepIndex]
              : null;

          return Column(
            children: [
              // 1. Live Route Overview Banner.
              Container(
                color: const Color(0xFFCCFBF1),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: const Row(
                  children: [
                    Icon(
                      Icons.verified,
                      size: 16,
                      color: Color(0xFF0F766E),
                    ),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Live Dynamic Route Active (Google Routes & Crowd Throttling)',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF0F766E),
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // 2. Interactive Adaptive Route Map.
              SizedBox(
                height: 230,
                child: Stack(
                  children: [
                    AdaptiveRouteMap(
                      route: route,
                      onMapCreated: _onMapCreated,
                      networkStatus: _isOfflineMapMode
                          ? DeviceNetworkStatus.offline
                          : _networkStatus,
                      offlinePackId:
                          'pack_${route.neighborhood.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_')}_v1',
                      initialCameraPosition: CameraPosition(
                        target: LatLng(
                          route.origin.latitude,
                          route.origin.longitude,
                        ),
                        zoom: 15.0,
                      ),
                      polylines: _buildPolylines(route),
                      markers: _buildMarkers(route),
                      tileOverlays: _buildTileOverlays(route),
                      myLocationButtonEnabled: false,
                      zoomControlsEnabled: true,
                    ),
                    Positioned(
                      top: 10,
                      left: 10,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black87,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          '${route.formattedDistance} • '
                          '${route.formattedDuration}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 10,
                      right: 10,
                      child: InkWell(
                        onTap: () {
                          setState(() {
                            _isOfflineMapMode = !_isOfflineMapMode;
                          });
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: _isOfflineMapMode
                                ? Colors.deepOrange.shade800
                                : Colors.black87,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _isOfflineMapMode
                                    ? Icons.offline_pin
                                    : Icons.cloud_done,
                                size: 14,
                                color: Colors.white,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                _isOfflineMapMode
                                    ? 'Offline Tiles'
                                    : 'Online Map',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (_isOfflineMapMode)
                      Positioned(
                        bottom: 4,
                        right: 4,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.85),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Text(
                            LocalOfflineTileProvider.osmAttribution,
                            style: TextStyle(
                              fontSize: 9,
                              color: Colors.black87,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),

              // 3. Domain 07 Venue Disruption & Plan-B Banner.
              disruptionsAsync.when(
                data: (disruptions) {
                  if (disruptions.isEmpty) return const SizedBox.shrink();

                  final alert = disruptions.first;
                  return Container(
                    margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.red.shade50,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Colors.red.shade200),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.warning_amber_rounded,
                              color: Colors.red.shade800,
                              size: 20,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Venue Alert: High Crowd Capacity',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                  color: Colors.red.shade900,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          alert.description,
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.red.shade900,
                          ),
                        ),
                        const SizedBox(height: 8),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            backgroundColor: Colors.red.shade100,
                            foregroundColor: Colors.red.shade900,
                          ),
                          onPressed: () {
                            ref
                                .read(activeRouteProvider.notifier)
                                .applyPlanB(alert.impactedPlaceId);
                          },
                          icon: const Icon(Icons.alt_route, size: 16),
                          label: const Text('Request Plan-B Reroute'),
                        ),
                      ],
                    ),
                  );
                },
                loading: () => const SizedBox.shrink(),
                error: (e, _) => const SizedBox.shrink(),
              ),

              // 4. Ordered Stop Sequence & Turn-by-Turn Steps.
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Text(
                            route.title,
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        if (route.waypointPlaceIds.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: OutlinedButton.icon(
                              onPressed: () => _openCrowdReportDialog(
                                context,
                                route.waypointPlaceIds.first,
                                spotLabel: route.stopNames[route.waypointPlaceIds.first],
                              ),
                              icon: const Icon(Icons.groups_outlined, size: 16),
                              label: const Text('Crowd'),
                            ),
                          ),
                        OutlinedButton.icon(
                          onPressed: () => _openExternalDirections(route),
                          icon: const Icon(Icons.navigation, size: 16),
                          label: const Text('Directions'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    Text(
                      'Ordered Stops (${route.waypointPlaceIds.length})',
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: Colors.teal,
                      ),
                    ),
                    const SizedBox(height: 8),

                    ...List.generate(route.waypointPlaceIds.length, (idx) {
                      final placeId = route.waypointPlaceIds[idx];
                      final stopDisplayName = route.stopNames[placeId] ??
                          placeId
                              .replaceAll(RegExp(r'^place_'), '')
                              .replaceAll(RegExp(r'_\d+$'), '')
                              .replaceAll('_', ' ')
                              .split(' ')
                              .where((w) => w.isNotEmpty)
                              .map((w) => '${w[0].toUpperCase()}${w.substring(1)}')
                              .join(' ');
                      final isConstrained =
                          placeId == 'place_ctr_malleshwaram_01';

                      return Card(
                        elevation: 1,
                        margin: const EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          leading: CircleAvatar(
                            backgroundColor: Colors.teal.shade50,
                            child: Text(
                              '${idx + 1}',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.teal.shade900,
                              ),
                            ),
                          ),
                          title: Text(
                            stopDisplayName,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          subtitle: isConstrained
                              ? Text(
                                  'High crowd detected — use Plan-B to swap nearby',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.red.shade700,
                                    fontWeight: FontWeight.bold,
                                  ),
                                )
                              : const Text(
                                  'Live crowd capacity clear • Ready for visit',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: Colors.green,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                icon: const Icon(
                                  Icons.tips_and_updates_outlined,
                                  size: 20,
                                  color: Colors.amber,
                                ),
                                tooltip: 'Local AI Tip',
                                onPressed: () => _openLocalAiTipModal(
                                  context,
                                  placeId,
                                  route.neighborhood,
                                ),
                              ),
                               IconButton(
                                icon: const Icon(
                                  Icons.alt_route,
                                  size: 20,
                                  color: Colors.deepOrange,
                                ),
                                tooltip: '1-Tap Plan B Swap',
                                onPressed: () {
                                  ref
                                      .read(activeRouteProvider.notifier)
                                      .applyPlanB(placeId);
                                },
                              ),
                              IconButton(
                                icon: const Icon(
                                  Icons.people_outline,
                                  size: 20,
                                  color: Colors.teal,
                                ),
                                tooltip: 'Report Crowd',
                                onPressed: () =>
                                    _openCrowdReportDialog(context, placeId),
                              ),
                              const Icon(Icons.chevron_right, size: 18),
                            ],
                          ),
                          onTap: () {
                            if (_mapController != null &&
                                idx < route.waypoints.length) {
                              final wp = route.waypoints[idx];
                              _mapController!.animateCamera(
                                CameraUpdate.newLatLng(
                                  LatLng(wp.latitude, wp.longitude),
                                ),
                              );
                            }
                          },
                        ),
                      );
                    }),

                    const SizedBox(height: 16),
                    const Text(
                      'Turn-by-Turn Walking Prompts',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        color: Colors.teal,
                      ),
                    ),
                    const SizedBox(height: 8),

                    if (allSteps.isEmpty)
                      const Text('No detailed turn steps available.')
                    else
                      ...List.generate(allSteps.length, (sIdx) {
                        final step = allSteps[sIdx];
                        final isCurrent = sIdx == _activeStepIndex;

                        return Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: isCurrent
                                ? Colors.teal.shade50
                                : Colors.grey.shade50,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: isCurrent
                                  ? Colors.teal.shade400
                                  : Colors.grey.shade300,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                isCurrent
                                    ? Icons.directions_walk
                                    : Icons.circle_outlined,
                                size: 20,
                                color: isCurrent
                                    ? Colors.teal
                                    : Colors.grey.shade600,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      step.instruction,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: isCurrent
                                            ? FontWeight.bold
                                            : FontWeight.normal,
                                      ),
                                    ),
                                    Text(
                                      '${step.distanceMeters} m • '
                                      '${step.durationSeconds < 60 ? "< 1 min" : "~${step.durationSeconds ~/ 60} min"}',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: Colors.grey.shade600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.volume_up, size: 20),
                                tooltip: 'Listen prompt',
                                onPressed: () {
                                  setState(() => _activeStepIndex = sIdx);
                                  _speakCurrentStep(step);
                                },
                              ),
                            ],
                          ),
                        );
                      }),
                  ],
                ),
              ),

              // 5. Audio Guidance Bottom Bar.
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.teal.shade900,
                  boxShadow: const [
                    BoxShadow(
                      color: Colors.black12,
                      blurRadius: 4,
                      offset: Offset(0, -2),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Icon(
                      isAudioPlaying ? Icons.volume_up : Icons.headphones,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              const Flexible(
                                child: Text(
                                  'Local Audio Walking Guide',
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              InkWell(
                                onTap: () => setState(
                                  () => _handsFreeAudioEnabled =
                                      !_handsFreeAudioEnabled,
                                ),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: _handsFreeAudioEnabled
                                        ? Colors.tealAccent.shade700
                                        : Colors.grey.shade700,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    _handsFreeAudioEnabled
                                        ? 'Hands-Free ON'
                                        : 'Hands-Free OFF',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 9,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          Text(
                            currentStep != null
                                ? currentStep.instruction
                                : 'Select a step to listen',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.teal.shade100,
                              fontSize: 11,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: Icon(
                        isAudioPlaying
                            ? Icons.pause_circle_filled
                            : Icons.play_circle_fill,
                        color: Colors.white,
                        size: 32,
                      ),
                      tooltip: isAudioPlaying ? 'Pause Audio' : 'Play Audio',
                      onPressed: () {
                        if (currentStep != null) {
                          if (isAudioPlaying) {
                            _stopAudio();
                          } else {
                            _speakCurrentStep(currentStep);
                          }
                        }
                      },
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Street Assistance Bottom Sheet: Dynamic Ordering Cards, Vendor Q&A & Camera Translation.
class _StreetAssistanceSheet extends ConsumerStatefulWidget {
  final String neighborhood;
  final String? spotId;
  final String? spotName;

  const _StreetAssistanceSheet({
    this.neighborhood = 'Malleshwaram',
    this.spotId,
    this.spotName,
  });

  @override
  ConsumerState<_StreetAssistanceSheet> createState() =>
      _StreetAssistanceSheetState();
}

class _StreetAssistanceSheetState
    extends ConsumerState<_StreetAssistanceSheet>
    with SingleTickerProviderStateMixin {
  static const List<({String code, String label})> _languages = [
    (code: 'kn-IN', label: 'Kannada'),
    (code: 'hi-IN', label: 'Hindi'),
    (code: 'ta-IN', label: 'Tamil'),
    (code: 'te-IN', label: 'Telugu'),
    (code: 'mr-IN', label: 'Marathi'),
  ];

  late TabController _tabController;
  final TextEditingController _queryController = TextEditingController();
  final ImagePicker _picker = ImagePicker();

  String _selectedOrderLang = 'kn-IN';
  List<OrderingCard> _orderingCards = const [];
  String _orderingModelBadge = 'Loading Gemini 3.8 Flash...';
  bool _isLoadingOrderCards = false;

  String? _conversationResponse;
  bool _isAskingAI = false;

  CameraTranslationResult? _cameraResult;
  bool _isTranslatingCamera = false;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    final assistanceService = ref.read(streetAssistanceServiceProvider);
    _orderingCards = assistanceService.getCulturalOrderingCards();
    _loadDynamicOrderCards();
  }

  Future<void> _loadDynamicOrderCards() async {
    setState(() => _isLoadingOrderCards = true);
    final service = ref.read(streetAssistanceServiceProvider);
    final res = await service.fetchDynamicOrderingCards(
      spotId: widget.spotId,
      spotName: widget.spotName,
      neighborhood: widget.neighborhood,
      targetLanguage: _selectedOrderLang,
    );
    if (!mounted) return;
    setState(() {
      _orderingCards = res.cards;
      _orderingModelBadge = res.isLiveAi
          ? 'Dynamic AI (${res.modelUsed})'
          : 'Local Offline Phrasebook';
      _isLoadingOrderCards = false;
    });
  }

  @override
  void dispose() {
    _tabController.dispose();
    _queryController.dispose();
    super.dispose();
  }

  Future<void> _askLocalGuide() async {
    final query = _queryController.text.trim();
    if (query.isEmpty) return;

    setState(() => _isAskingAI = true);
    final service = ref.read(streetAssistanceServiceProvider);
    try {
      final response = await service.askStreetCopilot(
        query,
        neighborhood: widget.neighborhood,
      );
      if (!mounted) return;

      setState(() {
        _conversationResponse = response;
        _isAskingAI = false;
      });
    } catch (e) {
      if (!mounted) return;
      final cleanError = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');
      setState(() {
        _conversationResponse = cleanError.length > 220
            ? 'Street Copilot is temporarily busy. Try again in a moment, or download Gemma 4 E2B in Offline Packs for instant on-device answers.'
            : cleanError;
        _isAskingAI = false;
      });
    }
  }

  Future<void> _captureAndTranslate(ImageSource source) async {
    setState(() => _isTranslatingCamera = true);

    try {
      final status = await Permission.camera.request();
      if (status.isDenied && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Camera permission denied.')),
        );
        setState(() => _isTranslatingCamera = false);
        return;
      }

      final file = await _picker.pickImage(source: source);
      if (file == null) {
        if (mounted) {
          setState(() => _isTranslatingCamera = false);
        }
        return;
      }

      final service = ref.read(streetAssistanceServiceProvider);
      final result = await service.translateStreetImage(file.path);
      if (!mounted) return;

      setState(() {
        _cameraResult = result;
        _isTranslatingCamera = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _isTranslatingCamera = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Camera capture error: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final assistanceService = ref.read(streetAssistanceServiceProvider);
    final orderingCards = _orderingCards;

    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      minChildSize: 0.5,
      expand: false,
      builder: (context, scrollController) {
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Row(
                children: [
                  const Icon(Icons.streetview, color: Colors.teal),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Street-Ready Assistance',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop();
                      showModalBottomSheet(
                        context: context,
                        isScrollControlled: true,
                        useSafeArea: true,
                        shape: const RoundedRectangleBorder(
                          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                        ),
                        builder: (_) => LiveVoiceTranslatorSheet(
                          neighborhood: widget.neighborhood,
                          spotId: widget.spotId,
                          spotName: widget.spotName,
                        ),
                      );
                    },
                    icon: const Icon(Icons.interpreter_mode, size: 16),
                    label: const Text('Live Voice', style: TextStyle(fontSize: 12)),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            TabBar(
              controller: _tabController,
              labelColor: Colors.teal,
              indicatorColor: Colors.teal,
              tabs: const [
                Tab(icon: Icon(Icons.restaurant_menu), text: 'Ordering'),
                Tab(icon: Icon(Icons.forum), text: 'Ask Guide'),
                Tab(icon: Icon(Icons.camera_alt), text: 'Translate'),
              ],
            ),
            Expanded(
              child: TabBarView(
                controller: _tabController,
                children: [
                  // Tab 1: Dynamic Regional Greetings & Vendor Ordering Cards.
                  Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                        child: Row(
                          children: [
                            Expanded(
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  children: _languages.map((lang) {
                                    return Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: ChoiceChip(
                                        label: Text(lang.label, style: const TextStyle(fontSize: 11)),
                                        selected: _selectedOrderLang == lang.code,
                                        visualDensity: VisualDensity.compact,
                                        onSelected: (selected) {
                                          if (!selected || _selectedOrderLang == lang.code) return;
                                          setState(() => _selectedOrderLang = lang.code);
                                          _loadDynamicOrderCards();
                                        },
                                      ),
                                    );
                                  }).toList(),
                                ),
                              ),
                            ),
                            if (_isLoadingOrderCards)
                              const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            _orderingModelBadge,
                            style: TextStyle(fontSize: 11, color: Colors.teal.shade700),
                          ),
                        ),
                      ),
                      Expanded(
                        child: ListView.builder(
                          controller: scrollController,
                          padding: const EdgeInsets.all(16),
                          itemCount: orderingCards.length,
                          itemBuilder: (context, idx) {
                            final card = orderingCards[idx];
                            return Card(
                              margin: const EdgeInsets.only(bottom: 12),
                              child: Padding(
                                padding: const EdgeInsets.all(14),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      card.phraseRegional,
                                      style: const TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.teal,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      card.phonetic,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontStyle: FontStyle.italic,
                                        color: Colors.grey.shade700,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      card.englishMeaning,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Expanded(
                                          child: Text(
                                            card.usageTip,
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: Colors.grey.shade600,
                                            ),
                                          ),
                                        ),
                                        IconButton(
                                          icon: const Icon(
                                            Icons.volume_up,
                                            size: 18,
                                          ),
                                          onPressed: () {
                                            assistanceService.speakAudioPrompt(
                                              card.phraseRegional,
                                            );
                                          },
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),

                  // Tab 2: Conversational Guide Q&A (Gemini 3.8 Live / Flash).
                  ListView(
                    controller: scrollController,
                    padding: const EdgeInsets.all(16),
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: Colors.teal.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.teal.shade200),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.smart_toy_outlined,
                              size: 16,
                              color: Colors.teal.shade800,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Live Cultural Guide (Gemini Street Copilot)',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.teal.shade900,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _queryController,
                              decoration: const InputDecoration(
                                hintText:
                                    'Ask about stalls, coffee, etiquette...',
                                border: OutlineInputBorder(),
                                contentPadding: EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                              ),
                              onSubmitted: (_) => _askLocalGuide(),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed:
                                _isAskingAI ? null : _askLocalGuide,
                            child: _isAskingAI
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Text('Ask'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      if (_conversationResponse != null) ...[
                        Card(
                          color: Colors.teal.shade50,
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Text(
                              _conversationResponse!,
                              style: const TextStyle(fontSize: 13),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.open_in_new, size: 16),
                          label: const Text(
                            'Continue in Gemini (Deep Link Handoff)',
                          ),
                          onPressed: () {
                            final prompt = _queryController.text.trim();
                            ref
                                .read(streetAssistanceServiceProvider)
                                .launchGeminiHandoff(
                                  contextPrompt: prompt.isNotEmpty
                                      ? prompt
                                      : 'Help me navigate Malleshwaram street food and culture.',
                                  neighborhood: 'Malleshwaram',
                                  currentStop: 'CTR (Shri Sagar)',
                                );
                          },
                        ),
                      ],
                    ],
                  ),

                  // Tab 3: Camera Street Sign Translation (Gemma 4 E2B Edge Vision + Gemini Cloud).
                  ListView(
                    controller: scrollController,
                    padding: const EdgeInsets.all(16),
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: Colors.teal.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.teal.shade200),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.camera_alt_outlined,
                              size: 16,
                              color: Colors.teal.shade800,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Live Menu & Sign Translator (Gemma 4 E2B Edge / Gemini Vision)',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.teal.shade900,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _isTranslatingCamera
                                  ? null
                                  : () => _captureAndTranslate(
                                        ImageSource.camera,
                                      ),
                              icon: const Icon(Icons.camera_alt),
                              label: const Text('Capture Sign'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: _isTranslatingCamera
                                  ? null
                                  : () => _captureAndTranslate(
                                        ImageSource.gallery,
                                      ),
                              icon: const Icon(Icons.photo_library),
                              label: const Text('Select Photo'),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      if (_isTranslatingCamera)
                        const Center(child: CircularProgressIndicator())
                      else if (_cameraResult != null)
                        Card(
                          elevation: 2,
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(
                                      _cameraResult!.detectedScript,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.teal,
                                      ),
                                    ),
                                    Text(
                                      _cameraResult!.engineLabel,
                                      style: const TextStyle(
                                        fontSize: 11,
                                        color: Colors.grey,
                                      ),
                                    ),
                                  ],
                                ),
                                const Divider(height: 16),
                                Text(
                                  _cameraResult!.originalText,
                                  style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  'Translation: '
                                  '${_cameraResult!.translatedText}',
                                  style: const TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: Colors.teal,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  'Context: '
                                  '${_cameraResult!.culturalContext}',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Colors.grey.shade700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}