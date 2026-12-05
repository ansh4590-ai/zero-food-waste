import crypto from "crypto";

export interface ClassificationTokenPayload {
  userId: string;
  estimated_safe_hours: number | null;
  spoilage_risk: string | null;
  ai_confidence_score: number | null;
  priority_score: number | null;
  detected_items: string[] | null;
  freshness_score: number | null;
  quality_status: string | null;
}

const VALID_SPOILAGE_RISKS = new Set(["low", "medium", "high", "critical"]);
const VALID_QUALITY_STATUSES = new Set(["excellent", "good", "usable", "risky"]);

function clampNumber(value: unknown, min: number, max: number): number | null {
  if (typeof value !== "number" || !Number.isFinite(value)) return null;
  return Math.max(min, Math.min(max, Math.round(value)));
}

export function sanitizeClassificationMetrics(
  userId: string,
  raw: Record<string, unknown>
): ClassificationTokenPayload {
  const spoilageRaw = typeof raw.spoilage_risk === "string" ? raw.spoilage_risk.trim().toLowerCase() : null;
  const qualityRaw = typeof raw.quality_status === "string" ? raw.quality_status.trim().toLowerCase() : null;

  return {
    userId,
    estimated_safe_hours: clampNumber(raw.estimated_safe_hours, 0, 720),
    spoilage_risk: spoilageRaw && VALID_SPOILAGE_RISKS.has(spoilageRaw) ? spoilageRaw : null,
    ai_confidence_score: clampNumber(raw.confidence_score, 0, 100),
    priority_score: clampNumber(raw.priority_score, 0, 100),
    detected_items: Array.isArray(raw.detected_items)
      ? raw.detected_items
          .filter((item): item is string => typeof item === "string" && item.trim().length > 0)
          .map((item) => item.trim().slice(0, 60))
          .slice(0, 15)
      : null,
    freshness_score: clampNumber(raw.freshness_score, 0, 100),
    quality_status: qualityRaw && VALID_QUALITY_STATUSES.has(qualityRaw) ? qualityRaw : null,
  };
}

export function signFoodClassificationToken(
  secret: string,
  payload: ClassificationTokenPayload,
  ttlMs = 30 * 60 * 1000
): string {
  const envelope = {
    ...payload,
    exp: Date.now() + ttlMs,
  };
  const bodyB64 = Buffer.from(JSON.stringify(envelope), "utf8").toString("base64url");
  const sigB64 = crypto
    .createHmac("sha256", secret)
    .update(bodyB64)
    .digest("base64url");
  return `${bodyB64}.${sigB64}`;
}

export function verifyFoodClassificationToken(
  secret: string,
  token: unknown,
  expectedUserId: string
): { valid: true; payload: ClassificationTokenPayload } | { valid: false; error: string } {
  if (typeof token !== "string" || !token.includes(".")) {
    return { valid: false, error: "Invalid classification token format." };
  }
  const [bodyB64, sigB64, extra] = token.split(".");
  if (!bodyB64 || !sigB64 || extra !== undefined) {
    return { valid: false, error: "Malformed classification token." };
  }

  const expectedSig = crypto
    .createHmac("sha256", secret)
    .update(bodyB64)
    .digest();

  let providedSig: Buffer;
  try {
    providedSig = Buffer.from(sigB64, "base64url");
  } catch {
    return { valid: false, error: "Invalid token encoding." };
  }

  if (providedSig.byteLength !== expectedSig.byteLength || !crypto.timingSafeEqual(providedSig, expectedSig)) {
    return { valid: false, error: "Invalid classification signature." };
  }

  try {
    const parsed = JSON.parse(Buffer.from(bodyB64, "base64url").toString("utf8")) as Record<string, unknown>;
    if (typeof parsed.exp !== "number" || Date.now() > parsed.exp) {
      return { valid: false, error: "Classification token has expired." };
    }
    if (parsed.userId !== expectedUserId) {
      return { valid: false, error: "Classification token does not match the authenticated donor." };
    }
    return {
      valid: true,
      payload: sanitizeClassificationMetrics(expectedUserId, {
        ...parsed,
        confidence_score: parsed.ai_confidence_score,
      }),
    };
  } catch {
    return { valid: false, error: "Malformed classification token payload." };
  }
}
