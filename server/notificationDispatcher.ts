export interface NotificationOutboxClient {
  from: (table: string) => any;
  auth?: {
    admin?: {
      getUserById: (id: string) => Promise<{ data?: { user?: { email?: string | null } | null }; error: unknown }>;
    };
  };
}

export interface EmailTransport {
  sendEmail: (args: { to: string; subject: string; text: string }) => Promise<{ ok: boolean; error?: string }>;
}

function createEnvEmailTransport(): EmailTransport | null {
  const resendKey = process.env.RESEND_API_KEY?.trim();
  const fromEmail = process.env.EMAIL_FROM?.trim() || "Zero Food Waste <noreply@zerofoodwaste.app>";
  if (resendKey) {
    return {
      sendEmail: async ({ to, subject, text }) => {
        const res = await fetch("https://api.resend.com/emails", {
          method: "POST",
          headers: {
            Authorization: `Bearer ${resendKey}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ from: fromEmail, to: [to], subject, text }),
        });
        if (!res.ok) {
          const msg = await res.text().catch(() => `HTTP ${res.status}`);
          return { ok: false, error: msg.slice(0, 200) };
        }
        return { ok: true };
      },
    };
  }

  const webhookUrl = process.env.EMAIL_WEBHOOK_URL?.trim();
  if (webhookUrl) {
    return {
      sendEmail: async ({ to, subject, text }) => {
        const res = await fetch(webhookUrl, {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            ...(process.env.EMAIL_WEBHOOK_SECRET
              ? { Authorization: `Bearer ${process.env.EMAIL_WEBHOOK_SECRET}` }
              : {}),
          },
          body: JSON.stringify({ to, subject, text }),
        });
        if (!res.ok) {
          return { ok: false, error: `Webhook returned HTTP ${res.status}` };
        }
        return { ok: true };
      },
    };
  }

  return null;
}

/**
 * Checklist #17: Processes queued email deliveries in `notification_deliveries`,
 * re-checking each recipient's `profiles.notification_preferences.email` flag before dispatch.
 */
export async function dispatchPendingNotificationDeliveries(
  client: NotificationOutboxClient,
  opts?: { limit?: number; transport?: EmailTransport | null }
): Promise<{ processed: number; sent: number; skippedByPreference: number; unconfigured: number; failed: number }> {
  const limit = opts?.limit ?? 25;
  const transport = opts?.transport !== undefined ? opts.transport : createEnvEmailTransport();

  const { data: rows, error } = await client
    .from("notification_deliveries")
    .select("id, notification_id, user_id, channel, preference_enabled")
    .eq("channel", "email")
    .eq("status", "pending")
    .order("created_at", { ascending: true })
    .limit(limit);

  if (error || !Array.isArray(rows) || rows.length === 0) {
    return { processed: 0, sent: 0, skippedByPreference: 0, unconfigured: 0, failed: 0 };
  }

  let sent = 0;
  let skippedByPreference = 0;
  let unconfigured = 0;
  let failed = 0;

  for (const row of rows as Array<{ id: string; notification_id: string; user_id: string }>) {
    const { data: profile } = await client
      .from("profiles")
      .select("notification_preferences")
      .eq("id", row.user_id)
      .maybeSingle();

    const emailAllowed = (profile?.notification_preferences as { email?: unknown } | null)?.email !== false;
    if (!emailAllowed) {
      await client
        .from("notification_deliveries")
        .update({ status: "skipped_by_preference", preference_enabled: false, processed_at: new Date().toISOString() })
        .eq("id", row.id);
      skippedByPreference++;
      continue;
    }

    if (!transport) {
      await client
        .from("notification_deliveries")
        .update({
          status: "provider_unconfigured",
          error_message: "Set RESEND_API_KEY or EMAIL_WEBHOOK_URL to deliver emails.",
          processed_at: new Date().toISOString(),
        })
        .eq("id", row.id);
      unconfigured++;
      continue;
    }

    const { data: notif } = await client
      .from("notifications")
      .select("title, message")
      .eq("id", row.notification_id)
      .maybeSingle();

    const authUser = client.auth?.admin ? await client.auth.admin.getUserById(row.user_id) : null;
    const recipientEmail = authUser?.data?.user?.email;

    if (!recipientEmail || !notif) {
      await client
        .from("notification_deliveries")
        .update({
          status: "failed",
          error_message: "Missing recipient email or notification payload.",
          processed_at: new Date().toISOString(),
        })
        .eq("id", row.id);
      failed++;
      continue;
    }

    const sendRes = await transport.sendEmail({
      to: recipientEmail,
      subject: String(notif.title || "Zero Food Waste Alert"),
      text: String(notif.message || ""),
    });

    if (sendRes.ok) {
      await client
        .from("notification_deliveries")
        .update({ status: "sent", error_message: null, processed_at: new Date().toISOString() })
        .eq("id", row.id);
      sent++;
    } else {
      await client
        .from("notification_deliveries")
        .update({
          status: "failed",
          error_message: (sendRes.error || "Delivery failed").slice(0, 200),
          processed_at: new Date().toISOString(),
        })
        .eq("id", row.id);
      failed++;
    }
  }

  return {
    processed: rows.length,
    sent,
    skippedByPreference,
    unconfigured,
    failed,
  };
}
