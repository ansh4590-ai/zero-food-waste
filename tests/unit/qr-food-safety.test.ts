import test from "node:test";
import assert from "node:assert/strict";
import {
  formatVerifyQrResult,
  handleReportUnsafeHandoff,
} from "../../server/qrSafety.ts";

test("verify-qr formatting forwards in-transit expiry code and unsafeHandoffRequired flag", () => {
  const res = formatVerifyQrResult({
    success: false,
    code: "FOOD_EXPIRED_IN_TRANSIT",
    unsafe_handoff_required: true,
    task_id: "11111111-1111-4111-8111-111111111111",
    error: "Delivery blocked: food expired during transit.",
  });

  assert.equal(res.status, 400);
  assert.equal(res.verified, false);
  assert.deepEqual(res.body, {
    success: false,
    code: "FOOD_EXPIRED_IN_TRANSIT",
    unsafeHandoffRequired: true,
    taskId: "11111111-1111-4111-8111-111111111111",
    error: "Delivery blocked: food expired during transit.",
  });
});

test("verify-qr formatting forwards pre-pickup food expiry and window codes cleanly", () => {
  const expiredPickup = formatVerifyQrResult({
    success: false,
    code: "FOOD_EXPIRED",
    unsafe_handoff_required: false,
    task_id: "11111111-1111-4111-8111-111111111111",
    error: "Pickup blocked: food has passed its safety expiry time.",
  });

  assert.equal(expiredPickup.status, 400);
  assert.equal(expiredPickup.body.code, "FOOD_EXPIRED");
  assert.equal(expiredPickup.body.unsafeHandoffRequired, undefined);

  const ok = formatVerifyQrResult({
    success: true,
    new_status: "picked_up",
    task_id: "11111111-1111-4111-8111-111111111111",
    type: "pickup",
  });
  assert.equal(ok.status, 200);
  assert.equal(ok.verified, true);
  assert.deepEqual(ok.body, {
    success: true,
    newStatus: "picked_up",
    taskId: "11111111-1111-4111-8111-111111111111",
    type: "pickup",
  });
});

test("report-unsafe rejects missing disposal confirmation and invalid inputs before RPC", async () => {
  let called = false;
  const mockClient = {
    rpc: async () => {
      called = true;
      return { data: { success: true }, error: null };
    },
  };

  const badId = await handleReportUnsafeHandoff({
    client: mockClient,
    taskId: "not-a-uuid",
    volunteerId: "vol-1",
    reason: "food_expired_in_transit",
    disposalConfirmed: true,
  });
  assert.equal(badId.status, 400);
  assert.equal(called, false);

  const noConfirm = await handleReportUnsafeHandoff({
    client: mockClient,
    taskId: "11111111-1111-4111-8111-111111111111",
    volunteerId: "vol-1",
    reason: "food_expired_in_transit",
    disposalConfirmed: false,
  });
  assert.equal(noConfirm.status, 400);
  assert.equal(called, false);
});

test("report-unsafe invokes RPC and returns 200 on confirmed unsafe disposal", async () => {
  let capturedArgs: Record<string, unknown> | undefined;
  const res = await handleReportUnsafeHandoff({
    client: {
      rpc: async (fn, args) => {
        assert.equal(fn, "report_unsafe_food_handoff");
        capturedArgs = args;
        return {
          data: {
            success: true,
            unsafe_handoff_recorded: true,
            task_status: "cancelled",
            listing_status: "expired",
          },
          error: null,
        };
      },
    },
    taskId: "11111111-1111-4111-8111-111111111111",
    volunteerId: "vol-1",
    reason: "food_expired_in_transit",
    notes: "Smelled sour upon arrival after traffic delay",
    disposalConfirmed: true,
  });

  assert.equal(res.status, 200);
  assert.equal(res.body.listing_status, "expired");
  assert.equal(res.body.task_status, "cancelled");
  assert.deepEqual(capturedArgs, {
    p_task_id: "11111111-1111-4111-8111-111111111111",
    p_volunteer_id: "vol-1",
    p_reason: "food_expired_in_transit",
    p_notes: "Smelled sour upon arrival after traffic delay",
    p_disposal_confirmed: true,
  });
});
