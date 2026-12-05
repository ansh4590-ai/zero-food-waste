import test from "node:test";
import assert from "node:assert/strict";
import { ROUTES, normalizeAppRoute } from "../../src/lib/constants.ts";
import { MAX_ROUTE_STOPS, optimizeDeliveryRoute } from "../../server/routeOptimizer.ts";
import { predictRegionalDemand, type DemandQueryClient } from "../../server/demandPrediction.ts";
import { validateSupportReportPayload } from "../../server/supportReports.ts";

// ── AUD-09: Broken Activity / Notification route normalization ───────────────

test("AUD-09: normalizes legacy /volunteer and /verification routes while keeping queries and hashes", () => {
  assert.equal(normalizeAppRoute("/volunteer"), ROUTES.TASKS);
  assert.equal(normalizeAppRoute("/volunteer/"), ROUTES.TASKS);
  assert.equal(normalizeAppRoute("/volunteer?tab=open#top"), "/tasks?tab=open#top");
  assert.equal(normalizeAppRoute("/volunteer/abc-123"), "/tasks/abc-123");
  assert.equal(normalizeAppRoute("/verification"), ROUTES.VERIFY);
  assert.equal(normalizeAppRoute("/verification#kyc"), "/verify#kyc");

  // Unrelated routes should remain intact (note: /volunteerism should not rewrite)
  assert.equal(normalizeAppRoute("/volunteerism"), "/volunteerism");
  assert.equal(normalizeAppRoute("requests"), "/requests");
  assert.equal(normalizeAppRoute(null, ROUTES.NOTIFICATIONS), ROUTES.NOTIFICATIONS);
  assert.equal(normalizeAppRoute("   ", ROUTES.ACTIVITY), ROUTES.ACTIVITY);
  assert.equal(normalizeAppRoute("https://example.com/volunteer"), "https://example.com/volunteer");
});

// ── AUD-18: Route optimizer validation & bounds ──────────────────────────────

test("AUD-18: rejects malformed startLocation, bad stops, and oversized stop arrays", () => {
  assert.equal(optimizeDeliveryRoute(null, []).status, 400);
  assert.equal(optimizeDeliveryRoute({ lat: 95, lng: 75 }, []).status, 400);
  assert.equal(optimizeDeliveryRoute({ lat: 26.9, lng: Number.NaN }, []).status, 400);
  assert.equal(optimizeDeliveryRoute([26.9, 75.8], []).status, 400);
  assert.equal(optimizeDeliveryRoute({ lat: 26.9, lng: 75.8 }, "not-an-array").status, 400);

  const badStop = optimizeDeliveryRoute(
    { lat: 26.9, lng: 75.8 },
    [{ lat: 26.91, lng: 75.81 }, { lat: 26.92, lng: 181 }]
  );
  assert.equal(badStop.status, 400);
  assert.match(String(badStop.body.error), /stops\[1\]/);

  const tooManyStops = Array.from({ length: MAX_ROUTE_STOPS + 1 }, (_, i) => ({
    lat: 26.9 + i * 0.001,
    lng: 75.8 + i * 0.001,
  }));
  const capped = optimizeDeliveryRoute({ lat: 26.9, lng: 75.8 }, tooManyStops);
  assert.equal(capped.status, 400);
  assert.match(String(capped.body.error), /cannot exceed 50/);
});

test("AUD-18: handles empty stops and orders multi-stop deliveries nearest-first", () => {
  const empty = optimizeDeliveryRoute({ lat: 26.9, lng: 75.8 }, []);
  assert.equal(empty.status, 200);
  assert.deepEqual(empty.body.optimized_visit_order, []);
  assert.equal(empty.body.total_estimated_distance_km, 0);

  const ordered = optimizeDeliveryRoute(
    { lat: 26.9, lng: 75.8 },
    [
      { id: "far", lat: 27.1, lng: 76.0 },
      { id: "near", lat: 26.91, lng: 75.81 },
    ]
  );
  assert.equal(ordered.status, 200);
  const route = ordered.body.optimized_visit_order as Array<{ id: string }>;
  assert.deepEqual(route.map((s) => s.id), ["near", "far"]);
  assert.ok(Number(ordered.body.total_estimated_distance_km) > 0);
  assert.ok(Number(ordered.body.estimated_total_time_minutes) >= 20);
});

// ── AUD-17: Regional demand prediction using historical DB aggregation ───────

function createMockDemandClient(rows: unknown[], error: unknown = null): DemandQueryClient {
  return {
    from: () => ({
      select: () => ({
        gte: async () => ({ data: error ? null : rows, error }),
      }),
    }),
  };
}

test("AUD-17: computes deterministic historical 30d/7d demand forecast with spatial bbox filtering", async () => {
  const nowIso = new Date().toISOString();
  const twentyDaysAgoIso = new Date(Date.now() - 20 * 24 * 60 * 60 * 1000).toISOString();
  const client = createMockDemandClient([
    {
      created_at: nowIso,
      drop_lat: 26.91,
      drop_lng: 75.79,
      food_listings: { food_category: "cooked_meal", quantity_description: "30 meals" },
    },
    {
      created_at: twentyDaysAgoIso,
      drop_lat: 26.92,
      drop_lng: 75.8,
      food_listings: { food_category: "bakery", quantity_description: "15 loaves" },
    },
    {
      // Outside Jaipur bbox (Mumbai)
      created_at: nowIso,
      drop_lat: 19.07,
      drop_lng: 72.87,
      food_listings: { food_category: "raw_produce", quantity_description: "100 kg" },
    },
  ]);

  const res = await predictRegionalDemand(client, {
    latMin: 26.8,
    latMax: 27.0,
    lngMin: 75.7,
    lngMax: 75.9,
  });

  assert.equal(res.status, 200);
  assert.equal(res.body.is_simulation, false);
  assert.equal(res.body.methodology, "historical_30d_spatial_aggregation");
  assert.equal(res.body.sample_size, 2);
  assert.ok(Number(res.body.predicted_meals_needed_24h) >= 1);
  assert.deepEqual(res.body.top_3_food_types, ["cooked_meal", "bakery"]);
});

test("AUD-17: rejects inverted bounding boxes and handles DB failures cleanly", async () => {
  const client = createMockDemandClient([]);
  const badBbox = await predictRegionalDemand(client, {
    latMin: 28,
    latMax: 26,
    lngMin: 75,
    lngMax: 76,
  });
  assert.equal(badBbox.status, 400);

  const failingClient = createMockDemandClient([], new Error("connection refused"));
  const dbErr = await predictRegionalDemand(failingClient, {});
  assert.equal(dbErr.status, 503);
});

// ── AUD-13: Safety & abuse report payload validation ─────────────────────────

test("AUD-13: validates safety and support report payloads strictly", () => {
  assert.equal(validateSupportReportPayload(null).valid, false);
  assert.equal(
    validateSupportReportPayload({
      name: "A",
      email: "user@example.com",
      category: "Safety Incident",
      description: "Valid long enough message here.",
    }).valid,
    false
  );
  assert.equal(
    validateSupportReportPayload({
      name: "Ansh",
      email: "not-an-email",
      category: "Safety Incident",
      description: "Valid long enough message here.",
    }).valid,
    false
  );
  assert.equal(
    validateSupportReportPayload({
      name: "Ansh",
      email: "ansh@example.com",
      category: "Unknown Category",
      description: "Valid long enough message here.",
    }).valid,
    false
  );
  assert.equal(
    validateSupportReportPayload({
      name: "Ansh",
      email: "ansh@example.com",
      category: "Safety Incident",
      description: "short",
    }).valid,
    false
  );

  const ok = validateSupportReportPayload({
    name: "  Ansh Maheshwari ",
    email: " ANSH@Example.COM ",
    category: "Safety Incident",
    severity: "critical",
    subject: "Critical food safety concern",
    description: "Food container arrived unsealed past safe temperature.",
  });
  assert.equal(ok.valid, true);
  if (ok.valid) {
    assert.equal(ok.value.name, "Ansh Maheshwari");
    assert.equal(ok.value.email, "ansh@example.com");
    assert.equal(ok.value.severity, "critical");
    assert.equal(ok.value.category, "Safety Incident");
  }
});
