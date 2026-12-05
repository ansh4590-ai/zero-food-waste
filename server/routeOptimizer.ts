export const MAX_ROUTE_STOPS = 50;

export interface RoutePoint {
  lat: number;
  lng: number;
  [key: string]: unknown;
}

function isValidCoordinatePoint(value: unknown): value is RoutePoint {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const p = value as Record<string, unknown>;
  return (
    typeof p.lat === "number" &&
    Number.isFinite(p.lat) &&
    p.lat >= -90 &&
    p.lat <= 90 &&
    typeof p.lng === "number" &&
    Number.isFinite(p.lng) &&
    p.lng >= -180 &&
    p.lng <= 180
  );
}

function haversineKm(p1: RoutePoint, p2: RoutePoint): number {
  const R = 6371;
  const dLat = (p2.lat - p1.lat) * (Math.PI / 180);
  const dLon = (p2.lng - p1.lng) * (Math.PI / 180);
  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(p1.lat * (Math.PI / 180)) *
      Math.cos(p2.lat * (Math.PI / 180)) *
      Math.sin(dLon / 2) *
      Math.sin(dLon / 2);
  const c = 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
  return R * c;
}

/**
 * Validates coordinates & bounds and orders delivery stops via Nearest Neighbor TSP.
 */
export function optimizeDeliveryRoute(
  startLocation: unknown,
  stops: unknown
): { status: number; body: Record<string, unknown> } {
  if (!isValidCoordinatePoint(startLocation)) {
    return {
      status: 400,
      body: {
        error: "startLocation must contain finite lat (-90..90) and lng (-180..180).",
      },
    };
  }

  if (!Array.isArray(stops)) {
    return { status: 400, body: { error: "stops must be an array of coordinates." } };
  }

  if (stops.length > MAX_ROUTE_STOPS) {
    return {
      status: 400,
      body: { error: `stops cannot exceed ${MAX_ROUTE_STOPS} locations per request.` },
    };
  }

  for (let i = 0; i < stops.length; i++) {
    if (!isValidCoordinatePoint(stops[i])) {
      return {
        status: 400,
        body: {
          error: `stops[${i}] must contain finite lat (-90..90) and lng (-180..180).`,
        },
      };
    }
  }

  if (stops.length === 0) {
    return {
      status: 200,
      body: {
        optimized_visit_order: [],
        total_estimated_distance_km: 0,
        estimated_total_time_minutes: 0,
      },
    };
  }

  const unvisited = [...(stops as RoutePoint[])];
  let currentLocation: RoutePoint = startLocation;
  const optimizedOrder: RoutePoint[] = [];
  let totalDistance = 0;

  while (unvisited.length > 0) {
    let nearestIdx = 0;
    let minDistance = Infinity;

    for (let i = 0; i < unvisited.length; i++) {
      const dist = haversineKm(currentLocation, unvisited[i]);
      if (dist < minDistance) {
        minDistance = dist;
        nearestIdx = i;
      }
    }

    const nextStop = unvisited.splice(nearestIdx, 1)[0];
    optimizedOrder.push(nextStop);
    totalDistance += minDistance;
    currentLocation = nextStop;
  }

  const estimatedTimeMinutes =
    Math.round((totalDistance / 30) * 60) + stops.length * 10;

  return {
    status: 200,
    body: {
      optimized_visit_order: optimizedOrder,
      total_estimated_distance_km: parseFloat(totalDistance.toFixed(2)),
      estimated_total_time_minutes: estimatedTimeMinutes,
    },
  };
}
