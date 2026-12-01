import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';
import '../models/spot_card.dart';
import '../models/traveler_preferences.dart';
import '../providers/route_providers.dart';
import '../providers/spot_providers.dart';
import '../providers/traveler_providers.dart';
import '../services/group_capacity_service.dart';
import '../widgets/app_async_states.dart';
import '../widgets/spot_card_tile.dart';
import '../widgets/traveler_preference_summary_card.dart';
import '../widgets/vibe_chip_selector.dart';

/// Traveler Discovery Screen (Task D3 & Domain 06/02/09)
///
/// Integrates:
/// - Domain 02: Traveler Onboarding & Preference Profile
/// - Domain 09: Solo vs Group Exploration Mode
/// - Domain 06: Places & Spot Cards with Authenticity Scoring and Crowd Caps
/// - Preserves D1 Uncrowded Route Generation capability
class MatchVibeScreen extends ConsumerStatefulWidget {
  const MatchVibeScreen({super.key});

  @override
  ConsumerState<MatchVibeScreen> createState() => _MatchVibeScreenState();
}

class _MatchVibeScreenState extends ConsumerState<MatchVibeScreen> {
  // 0 = Curated Spot Cards, 1 = 3-Stop Route Builder
  int _selectedViewIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _hydrateActiveReservations());
  }

  Future<void> _hydrateActiveReservations() async {
    try {
      final active = await ref.read(groupCapacityServiceProvider).listMyReservations();
      if (mounted && active.isNotEmpty) {
        final merged = Map<String, BookedVisitModel>.from(ref.read(bookedVisitsProvider));
        merged.addAll(active);
        ref.read(bookedVisitsProvider.notifier).state = merged;
      }
    } catch (_) {
      // Non-fatal if offline
    }
  }

  static const List<String> _availableVibes = [
    'Street Food',
    'Local Coffee',
    'Local Crafts',
    'Heritage',
    'Quiet Walk',
    'Slow Pace',
  ];

  Future<void> _generateRankedRoute() async {
    ref.read(isGeneratingRouteProvider.notifier).state = true;
    ref.read(hasGeneratedRouteProvider.notifier).state = true;
    ref.read(matchedRouteProvider.notifier).state = [];
    ref.read(crowdedSpotsProvider.notifier).state = [];

    final selectedVibes = ref.read(selectedVibesProvider);
    final groupSize = ref.read(groupSizeProvider);
    final selectedHood = ref.read(selectedNeighborhoodFilterProvider);
    final allSpots = await ref.read(spotServiceProvider).getVerifiedSpots(
          neighborhood: selectedHood,
        );

    final sortedSpots = List<SpotCard>.from(allSpots)
      ..sort((a, b) {
        final scoreA = selectedVibes.isEmpty
            ? 0
            : a.vibeTags.where((tag) => selectedVibes.contains(tag)).length;
        final scoreB = selectedVibes.isEmpty
            ? 0
            : b.vibeTags.where((tag) => selectedVibes.contains(tag)).length;

        if (scoreB != scoreA) {
          return scoreB.compareTo(scoreA);
        }

        final ratioA =
            a.hourlyLimit > 0 ? a.currentVisitors / a.hourlyLimit : 1.0;
        final ratioB =
            b.hourlyLimit > 0 ? b.currentVisitors / b.hourlyLimit : 1.0;
        return ratioA.compareTo(ratioB);
      });

    final uncrowdedValid = <SpotCard>[];
    final crowdedOrTraps = <SpotCard>[];

    for (final spot in sortedSpots) {
      final remainingCapacity = spot.hourlyLimit - spot.currentVisitors;
      if (spot.isTouristTrap || remainingCapacity < groupSize) {
        crowdedOrTraps.add(spot);
      } else {
        uncrowdedValid.add(spot);
      }
    }

    if (!mounted) return;
    ref.read(matchedRouteProvider.notifier).state =
        uncrowdedValid.take(3).toList();
    ref.read(crowdedSpotsProvider.notifier).state = crowdedOrTraps;
    ref.read(isGeneratingRouteProvider.notifier).state = false;
  }

  void _addCrowdedSpotToRoute(SpotCard spot) {
    final currentCrowded = List<SpotCard>.from(ref.read(crowdedSpotsProvider));
    final currentRoute = List<SpotCard>.from(ref.read(matchedRouteProvider));

    currentCrowded.removeWhere((s) => s.id == spot.id);
    currentRoute.add(spot);

    ref.read(crowdedSpotsProvider.notifier).state = currentCrowded;
    ref.read(matchedRouteProvider.notifier).state = currentRoute;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${spot.spotName} added to your route.'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  String _crowdStatusLabel(SpotCard spot) {
    if (spot.isTouristTrap) {
      return 'Tourist Hotspot';
    }
    final slotsLeft = spot.hourlyLimit - spot.currentVisitors;
    if (slotsLeft <= 0) {
      return 'Full (${spot.currentVisitors}/${spot.hourlyLimit})';
    }
    return 'Only $slotsLeft slot(s) left';
  }

  Future<void> _openMapsLink(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || url.isEmpty) return;

    final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!launched && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not open Google Maps link.')),
      );
    }
  }

  void _showGreetingDialog(SpotCard spot) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.record_voice_over, color: Colors.teal),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Greeting Card: ${spot.spotName}',
                style: const TextStyle(fontSize: 16),
              ),
            ),
          ],
        ),
        content: Text(
          spot.greetingCard.isNotEmpty
              ? spot.greetingCard
              : 'No greeting message available for this spot.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _reserveHourlySlot(SpotCard spot) async {
    final groupService = ref.read(groupCapacityServiceProvider);
    final activeGroup = ref.read(activeGroupSessionProvider);
    int selectedPartySize = activeGroup != null
        ? activeGroup.members.length.clamp(1, 6)
        : ref.read(groupSizeProvider).clamp(1, 6);

    // Build next 4 hourly time slots in local time for clear user selection
    final nowLocal = DateTime.now();
    final slotOptions = List.generate(4, (offset) {
      final localHour = DateTime(
        nowLocal.year,
        nowLocal.month,
        nowLocal.day,
        nowLocal.hour,
      ).add(Duration(hours: offset));
      final utcHour = localHour.toUtc();
      final slotId = GroupCapacityService.deriveSlotId(forTime: utcHour);
      final startHour12 = localHour.hour % 12 == 0 ? 12 : localHour.hour % 12;
      final endHour12 = (localHour.hour + 1) % 12 == 0 ? 12 : (localHour.hour + 1) % 12;
      final startAmPm = localHour.hour >= 12 ? 'PM' : 'AM';
      final endAmPm = ((localHour.hour + 1) % 24) >= 12 ? 'PM' : 'AM';
      final label = offset == 0
          ? 'Now ($startHour12:00 $startAmPm – $endHour12:00 $endAmPm)'
          : '$startHour12:00 $startAmPm – $endHour12:00 $endAmPm';
      return (slotId: slotId, label: label);
    });
    String selectedSlotId = slotOptions.first.slotId;
    String selectedSlotLabel = slotOptions.first.label;

    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final remaining = (spot.hourlyLimit - spot.currentVisitors).clamp(0, spot.hourlyLimit);
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Reserve Slot • ${spot.spotName}',
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Currently ${spot.currentVisitors}/${spot.hourlyLimit} visitors ($remaining slot(s) open)',
                    style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Choose Time Window',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: slotOptions.map((opt) {
                      final isSel = selectedSlotId == opt.slotId;
                      return ChoiceChip(
                        label: Text(opt.label, style: const TextStyle(fontSize: 12)),
                        selected: isSel,
                        onSelected: (_) {
                          setSheetState(() {
                            selectedSlotId = opt.slotId;
                            selectedSlotLabel = opt.label;
                          });
                        },
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Party Size',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [1, 2, 3, 4].map((count) {
                      return ChoiceChip(
                        label: Text(count == 1 ? 'Solo (1)' : '$count Guests'),
                        selected: selectedPartySize == count,
                        onSelected: (_) {
                          setSheetState(() => selectedPartySize = count);
                        },
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: () => Navigator.of(ctx).pop(true),
                      icon: const Icon(Icons.event_available, size: 18),
                      label: Text('Confirm $selectedPartySize Slot(s)'),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );

    if (confirmed != true) return;

    try {
      final visit = await groupService.bookHourlySlot(
        placeId: spot.id,
        slotId: selectedSlotId,
        partySize: selectedPartySize,
        groupSessionId: activeGroup?.sessionId,
        memberUserIds: activeGroup?.members.map((m) => m.userId).toList(),
      );
      final updated = Map<String, BookedVisitModel>.from(ref.read(bookedVisitsProvider));
      updated[spot.id] = visit;
      ref.read(bookedVisitsProvider.notifier).state = updated;
      ref.invalidate(discoverySpotsProvider);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Reserved $selectedPartySize slot(s) at ${spot.spotName} • $selectedSlotLabel',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not reserve slot: $e')),
        );
      }
    }
  }

  Future<void> _checkInSlot(SpotCard spot, BookedVisitModel visit) async {
    try {
      final checked = await ref.read(groupCapacityServiceProvider).checkInHourlySlot(
            visitId: visit.visitId,
            latitude: spot.latitude,
            longitude: spot.longitude,
          );
      final updated = Map<String, BookedVisitModel>.from(ref.read(bookedVisitsProvider));
      updated[spot.id] = checked;
      ref.read(bookedVisitsProvider.notifier).state = updated;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Checked in at ${spot.spotName}!')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Check-in failed: $e')),
        );
      }
    }
  }

  Future<void> _cancelSlot(SpotCard spot, BookedVisitModel visit) async {
    try {
      await ref.read(groupCapacityServiceProvider).cancelHourlySlot(visit.visitId);
      final updated = Map<String, BookedVisitModel>.from(ref.read(bookedVisitsProvider));
      updated.remove(spot.id);
      ref.read(bookedVisitsProvider.notifier).state = updated;
      ref.invalidate(discoverySpotsProvider);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Released hourly slot at ${spot.spotName}.')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not cancel slot: $e')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final discoveryAsync = ref.watch(discoverySpotsProvider);
    final selectedNeighborhood = ref.watch(selectedNeighborhoodFilterProvider);
    final weatherContext = ref.watch(discoveryWeatherProvider);
    final groupBlend = ref.watch(groupBlendSummaryProvider);
    final bookedVisits = ref.watch(bookedVisitsProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Match Your Vibe'),
        actions: [
          IconButton(
            icon: const Icon(Icons.auto_awesome),
            tooltip: 'AI Trip Planner',
            onPressed: () => context.push('/planner'),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh Discovery',
            onPressed: () => ref.refresh(discoverySpotsProvider),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // 1. Live & Grounded Cultural Discovery Banner
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: const Color(0xFFCCFBF1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xFF14B8A6)),
            ),
            child: const Row(
              children: [
                Icon(
                  Icons.verified,
                  size: 18,
                  color: Color(0xFF0F766E),
                ),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Live & Verified Local Culture • Grounded via Google Maps & Everyday Insiders',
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

          // AI Trip Planner CTA Button
          Container(
            margin: const EdgeInsets.only(bottom: 14),
            width: double.infinity,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0F766E),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                elevation: 1,
              ),
              onPressed: () => context.push('/planner'),
              icon: const Icon(Icons.auto_awesome, size: 18),
              label: const Text(
                'Plan Custom Trip with AI (Solo / Squad)',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
              ),
            ),
          ),

          // 2. Domain 02 Traveler Preference Summary Card
          const TravelerPreferenceSummaryCard(),
          const SizedBox(height: 12),

          // 2b. Live Google Weather Context Banner (Stage 2 Promise #10)
          if (weatherContext != null && weatherContext.condition != 'UNAVAILABLE') ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              margin: const EdgeInsets.only(bottom: 10),
              decoration: BoxDecoration(
                color: weatherContext.isWalkingImpaired
                    ? Colors.orange.shade50
                    : Colors.blue.shade50,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: weatherContext.isWalkingImpaired
                      ? Colors.orange.shade300
                      : Colors.blue.shade200,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    weatherContext.isWalkingImpaired ? Icons.thunderstorm : Icons.wb_sunny_outlined,
                    size: 18,
                    color: weatherContext.isWalkingImpaired
                        ? Colors.orange.shade900
                        : Colors.blue.shade800,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Live Weather: ${weatherContext.condition} (${weatherContext.temperatureCelsius.toStringAsFixed(0)}°C)'
                      '${weatherContext.advisory != null ? ' • ${weatherContext.advisory}' : ''}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: weatherContext.isWalkingImpaired
                            ? Colors.orange.shade900
                            : Colors.blue.shade900,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],

          // 2c. Live Group Consensus Blend Banner (Stage 2 Promise #8)
          if (groupBlend != null) ...[
            Container(
              padding: const EdgeInsets.all(10),
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: Colors.indigo.shade50,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.indigo.shade200),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Squad ${groupBlend.sessionCode} • ${groupBlend.memberCount} Members • ${groupBlend.groupCohesionScore}% Cohesion',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Colors.indigo.shade900,
                    ),
                  ),
                  if (groupBlend.blendedVibeSummary.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      groupBlend.blendedVibeSummary,
                      style: TextStyle(fontSize: 11, color: Colors.indigo.shade800),
                    ),
                  ],
                  if (groupBlend.dietaryUnion.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      'Strict Dietary Union: ${groupBlend.dietaryUnion.join(', ')}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Colors.green.shade900,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 4),

          // 3. Segmented Navigation (Curated Spots vs Route Builder)
          SegmentedButton<int>(
            segments: const [
              ButtonSegment<int>(
                value: 0,
                icon: Icon(Icons.place_outlined),
                label: Text('Curated Spots'),
              ),
              ButtonSegment<int>(
                value: 1,
                icon: Icon(Icons.route_outlined),
                label: Text('Route Builder'),
              ),
            ],
            selected: {_selectedViewIndex},
            onSelectionChanged: (newSelection) {
              setState(() {
                _selectedViewIndex = newSelection.first;
              });
            },
          ),
          const SizedBox(height: 16),

          // 4. View Mode: Curated Spots (D3 Primary)
          if (_selectedViewIndex == 0) ...[
            // Neighborhood Filter Chips
            const Text(
              'Filter by Neighborhood',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  ChoiceChip(
                    label: const Text('All Neighborhoods'),
                    selected: selectedNeighborhood == null,
                    onSelected: (selected) {
                      if (selected) {
                        ref.read(selectedNeighborhoodFilterProvider.notifier).state =
                            null;
                      }
                    },
                  ),
                  const SizedBox(width: 8),
                  ...TravelerPreferencesDocument.supportedNeighborhoods.map((hood) {
                    final isSelected = selectedNeighborhood == hood;
                    return Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(hood),
                        selected: isSelected,
                        onSelected: (selected) {
                          ref.read(selectedNeighborhoodFilterProvider.notifier).state =
                              selected ? hood : null;
                        },
                      ),
                    );
                  }),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // Async State Display for Discovered Places
            discoveryAsync.when(
              loading: () => const Padding(
                padding: EdgeInsets.symmetric(vertical: 32),
                child: AppLoadingIndicator(
                  message: 'Curating authentic spots matching your taste profile...',
                ),
              ),
              error: (err, stack) => AppErrorStateWidget(
                message: 'Unable to Load Discovery: $err',
                onRetry: () => ref.refresh(discoverySpotsProvider),
              ),
              data: (spots) {
                if (spots.isEmpty) {
                  return AppEmptyStateWidget(
                    title: 'No Matching Spots Found',
                    subtitle:
                        'No local gems currently match this neighborhood and preference filter. Try clearing the filter or adjusting your dietary/budget preferences.',
                    action: OutlinedButton(
                      onPressed: () {
                        ref.read(selectedNeighborhoodFilterProvider.notifier).state =
                            null;
                      },
                      child: const Text('Reset Neighborhood Filter'),
                    ),
                  );
                }

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '${spots.length} Verified Spot${spots.length > 1 ? 's' : ''} Found',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                            color: Colors.blueGrey,
                          ),
                        ),
                        Text(
                          'Live Maps Grounded',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.grey.shade600,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    ...spots.map((spot) {
                      final booked = bookedVisits[spot.id];
                      return SpotCardTile(
                        spot: spot,
                        onGreetingTap: () => _showGreetingDialog(spot),
                        actions: [
                          if (booked == null)
                            FilledButton.tonalIcon(
                              onPressed: spot.isThrottled ? null : () => _reserveHourlySlot(spot),
                              icon: const Icon(Icons.event_available, size: 14),
                              label: Text(
                                spot.isThrottled ? 'Slot Full' : 'Reserve Hourly Slot',
                                style: const TextStyle(fontSize: 12),
                              ),
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              ),
                            )
                          else if (booked.status != 'COMPLETED') ...[
                            FilledButton.icon(
                              onPressed: () => _checkInSlot(spot, booked),
                              icon: const Icon(Icons.check_circle_outline, size: 14),
                              label: const Text('Check In', style: TextStyle(fontSize: 12)),
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              ),
                            ),
                            OutlinedButton(
                              onPressed: () => _cancelSlot(spot, booked),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              ),
                              child: const Text('Cancel Slot', style: TextStyle(fontSize: 12)),
                            ),
                          ] else
                            Chip(
                              label: const Text('Checked In ✓', style: TextStyle(fontSize: 11)),
                              backgroundColor: Colors.green.shade100,
                              visualDensity: VisualDensity.compact,
                            ),
                          if (spot.mapsLink.isNotEmpty)
                            OutlinedButton.icon(
                              onPressed: () => _openMapsLink(spot.mapsLink),
                              icon: const Icon(Icons.map, size: 14),
                              label: const Text('Maps', style: TextStyle(fontSize: 12)),
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              ),
                            ),
                        ],
                      );
                    }),
                  ],
                );
              },
            ),
          ] else ...[
            // 5. View Mode: D1 Route Builder
            const Text(
              'Group Size (Crowd-Cap Check)',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [1, 2, 3, 4].map((count) {
                final currentGroupSize = ref.watch(groupSizeProvider);
                return ChoiceChip(
                  label: Text(count == 1 ? 'Solo (1)' : '$count Travelers'),
                  selected: currentGroupSize == count,
                  onSelected: (_) {
                    ref.read(groupSizeProvider.notifier).state = count;
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 16),
            const Text(
              'Select Your Interests',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            VibeChipSelector(
              availableVibes: _availableVibes,
              selectedVibes: ref.watch(selectedVibesProvider),
              onVibeToggled: (vibe) {
                final selectedVibes = ref.read(selectedVibesProvider);
                final newVibes = Set<String>.from(selectedVibes);
                if (newVibes.contains(vibe)) {
                  newVibes.remove(vibe);
                } else {
                  newVibes.add(vibe);
                }
                ref.read(selectedVibesProvider.notifier).state = newVibes;
              },
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: ref.watch(isGeneratingRouteProvider)
                  ? null
                  : _generateRankedRoute,
              icon: const Icon(Icons.route),
              label: const Text('Build 3-Stop Uncrowded Route'),
            ),
            const SizedBox(height: 20),
            if (ref.watch(isGeneratingRouteProvider))
              const AppLoadingIndicator(message: 'Generating uncrowded route...')
            else if (ref.watch(hasGeneratedRouteProvider)) ...[
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Recommended Uncrowded Route',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () {
                      final builtSpots = ref.read(matchedRouteProvider);
                      if (builtSpots.length >= 2) {
                        final hood = ref.read(selectedNeighborhoodFilterProvider);
                        ref.read(activeRouteProvider.notifier).loadRouteForSpots(
                              builtSpots,
                              neighborhood: hood,
                              routeTitle: hood != null && hood.isNotEmpty
                                  ? '$hood Uncrowded Trail'
                                  : 'Custom Uncrowded Trail',
                            );
                      }
                      context.push('/route');
                    },
                    icon: const Icon(Icons.map, size: 16),
                    label: const Text('Start Walking Tour'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (ref.watch(matchedRouteProvider).isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    'No uncrowded spots fit this group size right now. You can still pick from the crowded spots below.',
                  ),
                )
              else
                ...ref.watch(matchedRouteProvider).asMap().entries.map((entry) {
                  final stopIndex = entry.key + 1;
                  final spot = entry.value;
                  final groupSize = ref.watch(groupSizeProvider);
                  final slotsLeft = spot.hourlyLimit - spot.currentVisitors;
                  final isCrowdedChoice =
                      spot.isTouristTrap || slotsLeft < groupSize;

                  return Card(
                    margin: const EdgeInsets.only(bottom: 14),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              CircleAvatar(
                                radius: 14,
                                backgroundColor: isCrowdedChoice
                                    ? Colors.orange.shade700
                                    : Colors.teal.shade700,
                                child: Text(
                                  '$stopIndex',
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  spot.spotName,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: isCrowdedChoice
                                      ? Colors.orange.shade50
                                      : Colors.teal.shade50,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  isCrowdedChoice
                                      ? _crowdStatusLabel(spot)
                                      : '$slotsLeft slots left',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: isCrowdedChoice
                                        ? Colors.orange.shade900
                                        : Colors.teal.shade900,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            spot.infoParagraph,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (spot.greetingCard.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            InkWell(
                              onTap: () => _showGreetingDialog(spot),
                              child: Text(
                                'Greeting: ${spot.greetingCard}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.teal.shade800,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            children: [
                              if (spot.mapsLink.isNotEmpty)
                                TextButton.icon(
                                  onPressed: () => _openMapsLink(spot.mapsLink),
                                  icon: const Icon(Icons.navigation, size: 16),
                                  label: const Text('Maps'),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                }),
              if (ref.watch(crowdedSpotsProvider).isNotEmpty) ...[
                const SizedBox(height: 16),
                const Text(
                  'Crowded Spots / Traps (Excluded by Default)',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 10),
                ...ref.watch(crowdedSpotsProvider).map((spot) {
                  return Card(
                    color: Colors.grey.shade50,
                    margin: const EdgeInsets.only(bottom: 12),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  spot.spotName,
                                  style: const TextStyle(fontWeight: FontWeight.bold),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  _crowdStatusLabel(spot),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Colors.orange.shade900,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          OutlinedButton(
                            onPressed: () => _addCrowdedSpotToRoute(spot),
                            child: const Text('Add Anyway'),
                          ),
                        ],
                      ),
                    ),
                  );
                }),
              ],
            ],
          ],
        ],
      ),
    );
  }
}
