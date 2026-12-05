import test from "node:test";
import assert from "node:assert/strict";
import { evaluateAiQuotaRpc } from "../../server/aiQuotaLimiter.ts";
import { formatVerifyQrResult } from "../../server/qrSafety.ts";
import {
  MAX_KYC_FILE_BYTES,
  inspectImageBuffer,
  readBoundedBlob,
  redactExtractedIdentity,
} from "../../server/kycValidation.ts";

function makePngBuffer(width: number, height: number): Buffer {
  const buf = Buffer.alloc(32);
  // PNG signature
  Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(buf, 0);
  // IHDR chunk length (13) + "IHDR"
  buf.writeUInt32BE(13, 8);
  buf.write("IHDR", 12, "ascii");
  buf.writeUInt32BE(width, 16);
  buf.writeUInt32BE(height, 20);
  return buf;
}

function makeJpegBuffer(width: number, height: number): Buffer {
  // SOI (FF D8) + SOF0 marker (FF C0) + length (11) + precision (8) + height + width
  const buf = Buffer.alloc(20);
  buf[0] = 0xff;
  buf[1] = 0xd8;
  buf[2] = 0xff;
  buf[3] = 0xc0;
  buf.writeUInt16BE(11, 4);
  buf[6] = 8;
  buf.writeUInt16BE(height, 7);
  buf.writeUInt16BE(width, 9);
  buf[18] = 0xff;
  buf[19] = 0xd9;
  return buf;
}

// ── AUD-05: AI account quota fails closed in production ──────────────────────

test("AUD-05: production fails closed (503) on missing RPC, generic DB error, or exception", () => {
  const missingRpc = evaluateAiQuotaRpc({
    error: { code: "PGRST202", message: "Could not find the function public.consume_ai_quota" },
    nodeEnv: "production",
  });
  assert.equal(missingRpc.allow, false);
  assert.equal(missingRpc.status, 503);

  const broadWordError = evaluateAiQuotaRpc({
    error: { code: "08006", message: "rpc function connection dropped" },
    nodeEnv: "production",
  });
  assert.equal(broadWordError.allow, false);
  assert.equal(broadWordError.status, 503);

  const thrown = evaluateAiQuotaRpc({
    threw: new Error("timeout"),
    nodeEnv: "production",
  });
  assert.equal(thrown.allow, false);
  assert.equal(thrown.status, 503);
});

test("AUD-05: development bypasses ONLY on exact missing RPC codes, never on unrelated errors", () => {
  const devMissing = evaluateAiQuotaRpc({
    error: { code: "42883", message: "function public.consume_ai_quota does not exist" },
    nodeEnv: "development",
  });
  assert.equal(devMissing.allow, true);

  const devConnErr = evaluateAiQuotaRpc({
    error: { code: "57P01", message: "terminating rpc connection" },
    nodeEnv: "development",
  });
  assert.equal(devConnErr.allow, false);
  assert.equal(devConnErr.status, 503);

  const quotaHit = evaluateAiQuotaRpc({ data: false, error: null, nodeEnv: "production" });
  assert.equal(quotaHit.allow, false);
  assert.equal(quotaHit.status, 429);
  assert.equal(quotaHit.retryAfter, "60");

  const ok = evaluateAiQuotaRpc({ data: true, error: null, nodeEnv: "production" });
  assert.equal(ok.allow, true);
});

// ── AUD-06: Shared DB QR rate-limit formatting ───────────────────────────────

test("AUD-06: RATE_LIMITED RPC outcome returns HTTP 429 with Retry-After", () => {
  const res = formatVerifyQrResult({
    success: false,
    code: "RATE_LIMITED",
    retry_after: 42,
    error: "Too many failed attempts. Please wait 60 seconds.",
  });

  assert.equal(res.status, 429);
  assert.equal(res.verified, false);
  assert.equal(res.retryAfter, "42");
  assert.equal(res.body.code, "RATE_LIMITED");
});

// ── AUD-07: Aadhaar OCR redaction & minimization ─────────────────────────────

test("AUD-07: redactExtractedIdentity masks full 12-digit Aadhaar numbers and strips PII from name", () => {
  const ocr = "Government of India\nName: Priya Sharma 1234 5678 9012\nDOB: 01/01/1995\n1234 5678 9012";
  const redacted = redactExtractedIdentity(ocr);

  assert.equal(redacted.has_id_number, true);
  assert.equal(redacted.id_last4, "XXXX-XXXX-9012");
  assert.equal(JSON.stringify(redacted).includes("1234"), false);
  assert.equal(JSON.stringify(redacted).includes("5678"), false);
  assert.equal(redacted.name, "Priya Sharma");
});

// ── AUD-08: KYC binary validation, dimensions & bounded streaming ────────────

test("AUD-08: inspectImageBuffer accepts valid PNG/JPEG and rejects spoofed/tiny/huge files", () => {
  const validPng = inspectImageBuffer(makePngBuffer(800, 600));
  assert.equal(validPng.valid, true);
  assert.equal(validPng.mime, "image/png");
  assert.equal(validPng.width, 800);
  assert.equal(validPng.height, 600);

  const validJpeg = inspectImageBuffer(makeJpegBuffer(1024, 768));
  assert.equal(validJpeg.valid, true);
  assert.equal(validJpeg.mime, "image/jpeg");

  const spoofedSvg = inspectImageBuffer(Buffer.from("<svg xmlns='http://www.w3.org/2000/svg'></svg>"));
  assert.equal(spoofedSvg.valid, false);

  const tinyPng = inspectImageBuffer(makePngBuffer(20, 20));
  assert.equal(tinyPng.valid, false);

  const bombPng = inspectImageBuffer(makePngBuffer(12000, 12000));
  assert.equal(bombPng.valid, false);
});

test("AUD-08: readBoundedBlob rejects oversized payloads before full buffering", async () => {
  const oversizedBlob = {
    size: MAX_KYC_FILE_BYTES + 1,
    arrayBuffer: async () => {
      throw new Error("Should not buffer oversized blob");
    },
  };
  const fastReject = await readBoundedBlob(oversizedBlob, MAX_KYC_FILE_BYTES);
  assert.equal(fastReject.buffer, null);
  assert.match(fastReject.error || "", /5 MiB/);

  // Streaming check when size property is missing/spoofed (stops pulling remaining chunks once limit crossed)
  let cancelled = false;
  let chunksPulled = 0;
  const fakeStreamBlob = {
    stream: () =>
      new ReadableStream<Uint8Array>({
        pull(controller) {
          chunksPulled++;
          controller.enqueue(new Uint8Array(3 * 1024 * 1024));
          if (chunksPulled >= 3) {
            controller.close();
          }
        },
        cancel() {
          cancelled = true;
        },
      }),
    arrayBuffer: async () => Buffer.alloc(0).buffer,
  };
  const streamReject = await readBoundedBlob(fakeStreamBlob, MAX_KYC_FILE_BYTES);
  assert.equal(streamReject.buffer, null);
  assert.equal(chunksPulled, 2);
  assert.equal(cancelled, true);
});
