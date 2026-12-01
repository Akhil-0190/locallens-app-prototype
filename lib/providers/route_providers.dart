import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/spot_card.dart';
import '../models/walking_route.dart';
import '../providers/spot_providers.dart';
import '../services/route_service.dart';
import '../services/street_assistance_service.dart';

final routeServiceProvider = Provider<RouteService>((ref) {
  final db = ref.watch(appDatabaseProvider);
  return RouteService(db: db);
});

final streetAssistanceServiceProvider = Provider<StreetAssistanceService>((ref) {
  return StreetAssistanceService();
});

/// Async state for the active walking route
final activeRouteProvider =
    StateNotifierProvider<ActiveRouteNotifier, AsyncValue<WalkingRoute>>((ref) {
  final service = ref.watch(routeServiceProvider);
  return ActiveRouteNotifier(service);
});

class ActiveRouteNotifier extends StateNotifier<AsyncValue<WalkingRoute>> {
  final RouteService _service;

  ActiveRouteNotifier(this._service) : super(const AsyncValue.loading()) {
    loadDefaultRoute();
  }

  void setActiveRoute(WalkingRoute route) {
    state = AsyncValue.data(route);
  }

  Future<void> loadRouteForSpots(
    List<SpotCard> spots, {
    String? neighborhood,
    String? routeTitle,
  }) async {
    final validSpots = spots.where((s) => s.id.isNotEmpty).take(5).toList();
    if (validSpots.length < 2) {
      return loadDefaultRoute();
    }
    state = const AsyncValue.loading();
    try {
      final hood = (neighborhood != null && neighborhood.isNotEmpty && neighborhood != 'All')
          ? neighborhood
          : (validSpots.first.neighborhood.isNotEmpty
              ? validSpots.first.neighborhood
              : 'Bengaluru');
      final title = routeTitle ?? '$hood Walking Trail';
      final route = await _service.getPersonalizedRoute(
        placeIds: validSpots.map((s) => s.id).toList(),
        spots: validSpots,
        routeTitle: title,
        neighborhood: hood,
      );
      // Merge human-readable spot names into route.stopNames
      final mergedNames = <String, String>{
        ...route.stopNames,
        for (final s in validSpots) s.id: s.spotName,
      };
      state = AsyncValue.data(
        WalkingRoute(
          routeId: route.routeId,
          title: route.title.isEmpty ? title : route.title,
          neighborhood: route.neighborhood.isEmpty ? hood : route.neighborhood,
          theme: route.theme,
          origin: route.origin,
          destination: route.destination,
          waypoints: route.waypoints,
          waypointPlaceIds: route.waypointPlaceIds.isNotEmpty
              ? route.waypointPlaceIds
              : validSpots.map((s) => s.id).toList(),
          stopNames: mergedNames,
          optimizedWaypointOrder: route.optimizedWaypointOrder,
          totalDistanceMeters: route.totalDistanceMeters,
          totalDurationSeconds: route.totalDurationSeconds,
          formattedDistance: route.formattedDistance,
          formattedDuration: route.formattedDuration,
          encodedPolyline: route.encodedPolyline,
          legs: route.legs,
          isMockData: route.isMockData,
          createdAt: route.createdAt,
          updatedAt: route.updatedAt,
        ),
      );
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> loadDefaultRoute() async {
    state = const AsyncValue.loading();
    try {
      final route = await _service.getPersonalizedRoute(
        placeIds: [
          'place_ctr_malleshwaram_01',
          'place_veena_stores_02',
          'place_kadu_temple_03',
        ],
      );
      state = AsyncValue.data(route);
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> applyPlanB(
    String constrainedPlaceId, {
    String disruptionType = 'VENUE_OVERCROWDED',
    String? disruptionDescription,
    bool preferIndoorAlternatives = false,
  }) async {
    final current = state.valueOrNull;
    if (current == null) return;

    state = const AsyncValue.loading();
    try {
      final altRoute = await _service.requestPlanBAlternative(
        originalRouteId: current.routeId,
        constrainedPlaceId: constrainedPlaceId,
        originalRoute: current,
        disruptionType: disruptionType,
        disruptionDescription: disruptionDescription,
        preferIndoorAlternatives: preferIndoorAlternatives,
      );
      state = AsyncValue.data(altRoute);
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }
}

/// Currently focused or selected route stop index
final selectedStopIndexProvider = StateProvider<int>((ref) => 0);

/// Active route venue constraints and disruptions evaluated live against active route
final activeDisruptionsProvider =
    FutureProvider<List<DisruptionAlert>>((ref) async {
  final service = ref.watch(routeServiceProvider);
  final route = ref.watch(activeRouteProvider).valueOrNull;
  return service.getActiveDisruptions(route: route);
});

/// Plan-B rerouting in progress state
final isRequestingPlanBProvider = StateProvider<bool>((ref) => false);

/// Audio guidance playing state
final isAudioPlayingProvider = StateProvider<bool>((ref) => false);
