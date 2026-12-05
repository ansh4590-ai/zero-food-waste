import { test, expect } from "@playwright/test";
import { loginAs } from "./helpers/auth";

test.describe("Support, Settings, and Activity Flows (AUD-09..AUD-15)", () => {
  test("AUD-13: Safety reporting card pre-fills quick form and submits report", async ({ page }) => {
    const capturedBodies: Array<Record<string, unknown>> = [];

    await page.route("**/api/support/report", async (route) => {
      capturedBodies.push(route.request().postDataJSON() as Record<string, unknown>);
      await route.fulfill({
        status: 201,
        contentType: "application/json",
        body: JSON.stringify({
          success: true,
          ticketId: "11111111-1111-1111-1111-111111111111",
          status: "open",
        }),
      });
    });

    await page.goto("/support");

    await page.getByRole("button", { name: /Critical food safety concern/i }).click();

    await expect(page.getByText("Priority Safety Report")).toBeVisible();
    await expect(page.getByLabel("Issue Type")).toHaveValue("Safety Incident");
    await expect(page.getByLabel("Urgency Level")).toHaveValue("critical");
    await expect(page.getByLabel("Subject")).toHaveValue("Critical food safety concern");

    await page.getByLabel("Your Name").fill("Asha Verma");
    await page.getByLabel("Email Address").fill("asha@example.com");
    await page.getByLabel("Issue description").fill("Food parcel had broken tamper seal upon arrival.");
    await page.getByRole("button", { name: /Send Request/i }).click();

    await expect(page.getByText(/Report recorded \(Safety Incident\)/i)).toBeVisible();
    await expect(page.getByText(/11111111/)).toBeVisible();

    expect(capturedBodies).toHaveLength(1);
    expect(capturedBodies[0]).toMatchObject({
      category: "Safety Incident",
      severity: "critical",
      email: "asha@example.com",
    });
  });

  test("AUD-10/11/12: Settings notification switches, password change, and account deletion work", async ({ page }) => {
    let savedPrefs = { email: true, push: true };
    let deleteAttempts = 0;

    await page.route("**/rest/v1/profiles*", async (route) => {
      const method = route.request().method();
      if (method === "GET") {
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify({ notification_preferences: savedPrefs }),
        });
        return;
      }
      if (method === "PATCH") {
        const patch = route.request().postDataJSON() as { notification_preferences?: { email: boolean; push: boolean } };
        if (patch.notification_preferences) {
          savedPrefs = patch.notification_preferences;
        }
        await route.fulfill({ status: 204, body: "" });
        return;
      }
      await route.continue();
    });

    await page.route("**/auth/v1/token*", async (route) => {
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({
          access_token: "mock-test-jwt-token",
          token_type: "bearer",
          expires_in: 3600,
          refresh_token: "mock-test-refresh-token",
          user: {
            id: "00000000-0000-0000-0000-000000000001",
            email: "donor@test.local",
            aud: "authenticated",
            role: "authenticated",
          },
        }),
      });
    });

    await page.route("**/auth/v1/user*", async (route) => {
      if (route.request().method() === "PUT") {
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify({
            id: "00000000-0000-0000-0000-000000000001",
            email: "donor@test.local",
          }),
        });
        return;
      }
      await route.continue();
    });

    await page.route("**/api/account", async (route) => {
      deleteAttempts++;
      if (deleteAttempts === 1) {
        await route.fulfill({
          status: 409,
          contentType: "application/json",
          body: JSON.stringify({
            error: "Complete active picked-up deliveries before deleting your account.",
          }),
        });
        return;
      }
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({ success: true }),
      });
    });

    await loginAs(page, "donor");
    await page.goto("/settings");

    // AUD-12: Persisted notification switches
    const emailSwitch = page.getByRole("switch", { name: "Toggle Email Notifications" });
    await expect(emailSwitch).toHaveAttribute("aria-checked", "true");
    await emailSwitch.click();
    await expect(emailSwitch).toHaveAttribute("aria-checked", "false");
    expect(savedPrefs).toEqual({ email: false, push: true });

    // AUD-11: Change Password modal + validation
    await page.getByRole("button", { name: "Change Password" }).click();
    await page.getByLabel("Current Password").fill("oldpassword1");
    await page.getByLabel("New Password", { exact: true }).fill("newpassword99");
    await page.getByLabel("Confirm New Password").fill("mismatch99");
    await page.getByRole("button", { name: "Update Password" }).click();
    await expect(page.getByText(/do not match/i)).toBeVisible();

    await page.getByLabel("Confirm New Password").fill("newpassword99");
    await page.getByRole("button", { name: "Update Password" }).click();
    await expect(page.getByRole("dialog")).toHaveCount(0);

    // AUD-10: Delete Account modal handles 409 blocker then 200 deletion
    await page.getByRole("button", { name: "Delete Account" }).click();
    const confirmDeleteBtn = page.getByRole("button", { name: "Permanently Delete" });
    await expect(confirmDeleteBtn).toBeDisabled();
    await page.getByLabel(/Type DELETE to confirm/i).fill("DELETE");
    await expect(confirmDeleteBtn).toBeEnabled();

    await confirmDeleteBtn.click();
    await expect(
      page.getByRole("dialog").getByRole("alert")
    ).toContainText(/Complete active picked-up deliveries/i);

    await confirmDeleteBtn.click();
    await expect(page).toHaveURL(/\/$/);
  });

  test("AUD-09/14/15: Activity surfaces DB errors, recovers on Retry, and normalizes legacy routes", async ({ page }) => {
    let failMode = true;

    await page.route("**/rest/v1/food_listings*", async (route) => {
      await route.fulfill({
        status: failMode ? 500 : 200,
        contentType: "application/json",
        body: JSON.stringify(failMode ? { message: "db unavailable" } : []),
      });
    });
    await page.route("**/rest/v1/food_requests*", async (route) => {
      await route.fulfill({ status: 200, contentType: "application/json", body: "[]" });
    });
    await page.route("**/rest/v1/volunteer_tasks*", async (route) => {
      await route.fulfill({ status: 200, contentType: "application/json", body: "[]" });
    });
    await page.route("**/rest/v1/notifications*", async (route) => {
      if (route.request().method() === "GET") {
        await route.fulfill({
          status: failMode ? 500 : 200,
          contentType: "application/json",
          body: JSON.stringify(
            failMode
              ? { message: "notifications offline" }
              : [
                  {
                    id: "22222222-2222-2222-2222-222222222222",
                    user_id: "fb5bf226-d896-4de1-ab33-a260044e6242",
                    type: "dispatch",
                    title: "Legacy Link Dispatch",
                    message: "Tap to inspect your pickup route.",
                    link: "/volunteer",
                    read: false,
                    created_at: new Date().toISOString(),
                  },
                ]
          ),
        });
        return;
      }
      await route.fulfill({ status: 204, body: "" });
    });

    await loginAs(page, "volunteer");
    await page.goto("/activity");

    await expect(page.getByText(/Activity Data Issue/i)).toBeVisible();

    failMode = false;
    await page.getByRole("button", { name: "Retry" }).click();

    await expect(page.getByText(/Activity Data Issue/i)).toHaveCount(0);
    const activityItem = page.getByText("Legacy Link Dispatch");
    await expect(activityItem).toBeVisible();
    await activityItem.click();

    await expect(page).toHaveURL(/\/tasks$/);
  });

  test("BUG-08 / #16: Admin uses audited signed-URL endpoint for KYC and triages Support & Safety tickets", async ({ page }) => {
    const nowIso = new Date().toISOString();
    const candidateId = "55555555-5555-4555-8555-555555555555";
    const ticketId = "66666666-6666-4666-8666-666666666666";
    const signedUrlRequests: string[] = [];
    const ticketPatches: Array<{ status?: string }> = [];

    let ticketState = {
      id: ticketId,
      user_id: candidateId,
      name: "Neha Verma",
      email: "neha@example.com",
      category: "Safety Incident",
      severity: "critical",
      subject: "Suspected spoiled batch reported at dropoff",
      description: "Temperature indicator exceeded threshold during transit.",
      status: "open",
      created_at: nowIso,
      updated_at: nowIso,
    };

    const kycCandidate = {
      id: candidateId,
      full_name: "Neha KYC Candidate",
      role: "volunteer",
      phone: "+919876543210",
      created_at: nowIso,
      verification_status: "pending",
      verification_rejection_reason: null,
      documents: {
        aadhaar: `verification/${candidateId}/aadhaar.jpg`,
        selfie: `verification/${candidateId}/selfie.jpg`,
      },
      is_verified: false,
      kyc_submitted_at: nowIso,
      location_lat: null,
      location_lng: null,
      kyc_score: 82,
      face_match_score: 91,
      kyc_auto_status: "manual_review",
      document_verified: true,
      extracted_data: { id_last4: "XXXX-XXXX-4321" },
    };

    await page.route("**/rest/v1/profiles*", async (route) => {
      const req = route.request();
      const accept = req.headers()["accept"] || "";
      if (req.method() === "HEAD") {
        await route.fulfill({
          status: 200,
          headers: { "content-range": "0-0/1" },
          body: "",
        });
        return;
      }
      if (accept.includes("vnd.pgrst.object")) {
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify({
            id: "admin-mock-id",
            full_name: "Admin Reviewer",
            role: "admin",
            verification_status: "approved",
            is_verified: true,
            notification_preferences: { email: true, push: true },
          }),
        });
        return;
      }
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        headers: { "content-range": "0-0/1" },
        body: JSON.stringify([kycCandidate]),
      });
    });

    await page.route("**/rest/v1/support_tickets*", async (route) => {
      const method = route.request().method();
      if (method === "GET") {
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify([ticketState]),
        });
        return;
      }
      if (method === "PATCH") {
        const patch = route.request().postDataJSON() as { status?: string };
        ticketPatches.push(patch);
        ticketState = {
          ...ticketState,
          status: patch.status || ticketState.status,
          updated_at: new Date().toISOString(),
        };
        await route.fulfill({ status: 204, body: "" });
        return;
      }
      await route.continue();
    });

    await page.route("**/api/admin/kyc/*/signed-urls", async (route) => {
      signedUrlRequests.push(route.request().url());
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({
          signedUrls: {
            aadhaar: "https://example.supabase.co/storage/v1/object/sign/identity_docs/aadhaar.jpg?token=mock",
            selfie: "https://example.supabase.co/storage/v1/object/sign/identity_docs/selfie.jpg?token=mock",
          },
          auditLogged: true,
        }),
      });
    });

    await loginAs(page, "admin");
    await page.goto("/admin");

    await expect(page.getByText("Neha KYC Candidate")).toBeVisible({ timeout: 15_000 });
    await page.getByRole("button", { name: "Review" }).first().click();

    await expect.poll(() => signedUrlRequests.length).toBe(1);
    expect(signedUrlRequests[0]).toContain(`/api/admin/kyc/${candidateId}/signed-urls`);
    await expect(page.getByText(/Review Identity: Neha KYC Candidate/i)).toBeVisible();
    await page.getByRole("button", { name: "Close", exact: true }).click();

    await page.getByRole("button", { name: /Support & Safety/i }).click();
    await expect(page.getByText("Safety & Support Ticket Queue")).toBeVisible();
    await expect(page.getByText("Suspected spoiled batch reported at dropoff")).toBeVisible();

    await page.getByRole("button", { name: /Start Review/i }).click();
    await expect.poll(() => ticketPatches.length).toBe(1);
    expect(ticketPatches[0]).toMatchObject({ status: "in_review" });
    await expect(page.getByRole("button", { name: "Resolve", exact: true })).toBeVisible();
  });

  test("BUG-07: Pending user can Withdraw & Replace KYC submission cleanly", async ({ page }) => {
    let withdrawCalls = 0;
    let currentStatus: "pending" | "unset" = "pending";

    await page.route("**/rest/v1/profiles*", async (route) => {
      if (route.request().method() === "GET") {
        await route.fulfill({
          status: 200,
          contentType: "application/json",
          body: JSON.stringify({
            verification_status: currentStatus,
            verification_rejection_reason: null,
            documents: currentStatus === "pending"
              ? { aadhaar: "verification/u1/aadhaar.jpg", selfie: "verification/u1/selfie.jpg" }
              : {},
            kyc_score: currentStatus === "pending" ? 78 : 0,
            face_match_score: currentStatus === "pending" ? 89 : null,
            kyc_auto_status: currentStatus === "pending" ? "manual_review" : "pending",
            document_verified: currentStatus === "pending",
          }),
        });
        return;
      }
      await route.continue();
    });

    await page.route("**/api/kyc/withdraw", async (route) => {
      withdrawCalls++;
      currentStatus = "unset";
      await route.fulfill({
        status: 200,
        contentType: "application/json",
        body: JSON.stringify({
          success: true,
          status: "unset",
          clearedPaths: ["verification/u1/aadhaar.jpg", "verification/u1/selfie.jpg"],
        }),
      });
    });

    await loginAs(page, "donor");
    await page.goto("/verify");

    const withdrawBtn = page.getByRole("button", { name: /Withdraw & Replace/i });
    await expect(withdrawBtn).toBeVisible({ timeout: 15_000 });
    await withdrawBtn.click();

    await expect.poll(() => withdrawCalls).toBe(1);
    await expect(page.getByRole("button", { name: /Withdraw & Replace/i })).toHaveCount(0);
    await expect(page.getByText(/Pending KYC application withdrawn/i)).toBeVisible();
  });
});
