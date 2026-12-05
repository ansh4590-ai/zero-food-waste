export const ALLOWED_SUPPORT_CATEGORIES = new Set([
  "Account Access",
  "Delivery Tracking",
  "Safety Incident",
  "General Feedback",
]);

export const ALLOWED_SUPPORT_SEVERITIES = new Set(["normal", "high", "critical"]);

const EMAIL_REGEX = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export interface ValidatedSupportReport {
  name: string;
  email: string;
  category: string;
  severity: "normal" | "high" | "critical";
  subject: string;
  description: string;
}

export function validateSupportReportPayload(
  body: unknown
): { valid: true; value: ValidatedSupportReport } | { valid: false; error: string } {
  if (!body || typeof body !== "object") {
    return { valid: false, error: "Invalid request payload." };
  }
  const b = body as Record<string, unknown>;

  const name = typeof b.name === "string" ? b.name.trim() : "";
  const email = typeof b.email === "string" ? b.email.trim().toLowerCase() : "";
  const category = typeof b.category === "string" ? b.category.trim() : "";
  const rawSeverity = typeof b.severity === "string" ? b.severity.trim().toLowerCase() : "normal";
  const subject = typeof b.subject === "string" ? b.subject.trim() : "";
  const description = typeof b.description === "string" ? b.description.trim() : "";

  if (name.length < 2 || name.length > 100) {
    return { valid: false, error: "Please provide your name (2–100 characters)." };
  }
  if (!EMAIL_REGEX.test(email) || email.length > 180) {
    return { valid: false, error: "Please provide a valid email address." };
  }
  if (!ALLOWED_SUPPORT_CATEGORIES.has(category)) {
    return { valid: false, error: "Please select a valid issue category." };
  }
  if (!ALLOWED_SUPPORT_SEVERITIES.has(rawSeverity)) {
    return { valid: false, error: "Invalid severity level." };
  }
  if (description.length < 10 || description.length > 2000) {
    return {
      valid: false,
      error: "Please describe the issue in detail (10–2000 characters).",
    };
  }

  return {
    valid: true,
    value: {
      name,
      email,
      category,
      severity: rawSeverity as "normal" | "high" | "critical",
      subject: subject.slice(0, 140),
      description,
    },
  };
}
