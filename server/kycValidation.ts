export const MAX_KYC_FILE_BYTES = 5 * 1024 * 1024; // 5 MiB
export const MIN_KYC_IMAGE_WIDTH = 100;
export const MIN_KYC_IMAGE_HEIGHT = 100;
export const MAX_KYC_IMAGE_DIMENSION = 10_000;
export const MAX_KYC_IMAGE_PIXELS = 40_000_000;

export const ALLOWED_KYC_MIME_TYPES = new Set([
  "image/jpeg",
  "image/png",
  "image/webp",
]);

export interface ImageInspectionResult {
  valid: boolean;
  mime?: "image/jpeg" | "image/png" | "image/webp";
  width?: number;
  height?: number;
  error?: string;
}

function parsePngDimensions(buf: Buffer): { width: number; height: number } | null {
  if (buf.length < 24) return null;
  // Verify IHDR chunk type at offset 12..15
  if (buf.toString("ascii", 12, 16) !== "IHDR") return null;
  const width = buf.readUInt32BE(16);
  const height = buf.readUInt32BE(20);
  return { width, height };
}

function parseWebpDimensions(buf: Buffer): { width: number; height: number } | null {
  if (buf.length < 30) return null;
  if (buf.toString("ascii", 0, 4) !== "RIFF" || buf.toString("ascii", 8, 12) !== "WEBP") {
    return null;
  }
  const chunkHeader = buf.toString("ascii", 12, 16);
  if (chunkHeader === "VP8 " && buf.length >= 30) {
    // Key frame start code: 0x9d 0x01 0x2a at bytes 23..25
    if (buf[23] !== 0x9d || buf[24] !== 0x01 || buf[25] !== 0x2a) return null;
    const width = buf.readUInt16LE(26) & 0x3fff;
    const height = buf.readUInt16LE(28) & 0x3fff;
    return { width, height };
  }
  if (chunkHeader === "VP8L" && buf.length >= 25) {
    if (buf[20] !== 0x2f) return null;
    const b1 = buf[21];
    const b2 = buf[22];
    const b3 = buf[23];
    const b4 = buf[24];
    const width = 1 + (((b2 & 0x3f) << 8) | b1);
    const height = 1 + (((b4 & 0x0f) << 10) | (b3 << 2) | ((b2 & 0xc0) >> 6));
    return { width, height };
  }
  if (chunkHeader === "VP8X" && buf.length >= 30) {
    const width = 1 + (buf[24] | (buf[25] << 8) | (buf[26] << 16));
    const height = 1 + (buf[27] | (buf[28] << 8) | (buf[29] << 16));
    return { width, height };
  }
  return null;
}

function parseJpegDimensions(buf: Buffer): { width: number; height: number } | null {
  if (buf.length < 4 || buf[0] !== 0xff || buf[1] !== 0xd8) return null;
  let offset = 2;
  while (offset + 3 < buf.length) {
    if (buf[offset] !== 0xff) {
      offset++;
      continue;
    }
    while (offset < buf.length && buf[offset] === 0xff) offset++;
    if (offset >= buf.length) break;
    const marker = buf[offset++];

    // Standalone markers with no length field
    if (marker === 0x00 || marker === 0x01 || (marker >= 0xd0 && marker <= 0xd9)) {
      if (marker === 0xd9) break; // EOI
      continue;
    }
    if (marker === 0xda) break; // SOS — image scan data follows; SOF appears before SOS

    if (offset + 2 > buf.length) break;
    const segLen = buf.readUInt16BE(offset);
    if (segLen < 2 || offset + segLen > buf.length) break;

    const isSof =
      marker >= 0xc0 &&
      marker <= 0xcf &&
      marker !== 0xc4 &&
      marker !== 0xc8 &&
      marker !== 0xcc;

    if (isSof && segLen >= 7 && offset + 7 <= buf.length) {
      const height = buf.readUInt16BE(offset + 3);
      const width = buf.readUInt16BE(offset + 5);
      return { width, height };
    }
    offset += segLen;
  }
  return null;
}

/**
 * Verifies magic bytes, actual image container format (JPEG/PNG/WebP), and decoded pixel bounds.
 */
export function inspectImageBuffer(buf: Buffer): ImageInspectionResult {
  if (!buf || buf.length === 0) {
    return { valid: false, error: "Uploaded image file is empty." };
  }
  if (buf.length > MAX_KYC_FILE_BYTES) {
    return { valid: false, error: "Uploaded image exceeds the 5 MiB maximum size limit." };
  }

  let mime: "image/jpeg" | "image/png" | "image/webp" | undefined;
  let dims: { width: number; height: number } | null = null;

  if (
    buf.length >= 8 &&
    buf[0] === 0x89 &&
    buf[1] === 0x50 &&
    buf[2] === 0x4e &&
    buf[3] === 0x47 &&
    buf[4] === 0x0d &&
    buf[5] === 0x0a &&
    buf[6] === 0x1a &&
    buf[7] === 0x0a
  ) {
    mime = "image/png";
    dims = parsePngDimensions(buf);
  } else if (buf.length >= 3 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) {
    mime = "image/jpeg";
    dims = parseJpegDimensions(buf);
  } else if (
    buf.length >= 12 &&
    buf.toString("ascii", 0, 4) === "RIFF" &&
    buf.toString("ascii", 8, 12) === "WEBP"
  ) {
    mime = "image/webp";
    dims = parseWebpDimensions(buf);
  }

  if (!mime) {
    return {
      valid: false,
      error: "Unsupported or corrupted image file. Only valid JPEG, PNG, and WebP images are accepted.",
    };
  }

  if (!dims || dims.width <= 0 || dims.height <= 0) {
    return {
      valid: false,
      error: "Could not decode image dimensions. Please upload an uncorrupted JPEG, PNG, or WebP photo.",
    };
  }

  if (dims.width < MIN_KYC_IMAGE_WIDTH || dims.height < MIN_KYC_IMAGE_HEIGHT) {
    return {
      valid: false,
      error: `Image resolution (${dims.width}x${dims.height}) is too small. Minimum required is ${MIN_KYC_IMAGE_WIDTH}x${MIN_KYC_IMAGE_HEIGHT}px.`,
    };
  }

  if (
    dims.width > MAX_KYC_IMAGE_DIMENSION ||
    dims.height > MAX_KYC_IMAGE_DIMENSION ||
    dims.width * dims.height > MAX_KYC_IMAGE_PIXELS
  ) {
    return {
      valid: false,
      error: `Image dimensions (${dims.width}x${dims.height}) exceed safe processing limits.`,
    };
  }

  return { valid: true, mime, width: dims.width, height: dims.height };
}

/**
 * Reads a Storage Blob safely up to `maxBytes` without buffering unbounded payloads into RAM.
 */
export async function readBoundedBlob(
  blob: { size?: number; type?: string; stream?: () => ReadableStream<Uint8Array>; arrayBuffer: () => Promise<ArrayBuffer> },
  maxBytes = MAX_KYC_FILE_BYTES
): Promise<{ buffer: Buffer | null; error?: string }> {
  if (typeof blob.size === "number" && blob.size > maxBytes) {
    return {
      buffer: null,
      error: `Document exceeds maximum allowed size of ${Math.round(maxBytes / (1024 * 1024))} MiB.`,
    };
  }

  if (typeof blob.stream === "function") {
    const reader = blob.stream().getReader();
    const chunks: Uint8Array[] = [];
    let total = 0;

    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        if (!value) continue;
        total += value.byteLength;
        if (total > maxBytes) {
          await reader.cancel().catch(() => {});
          return {
            buffer: null,
            error: `Document exceeds maximum allowed size of ${Math.round(maxBytes / (1024 * 1024))} MiB.`,
          };
        }
        chunks.push(value);
      }
      return { buffer: Buffer.concat(chunks) };
    } finally {
      reader.releaseLock();
    }
  }

  const ab = await blob.arrayBuffer();
  if (ab.byteLength > maxBytes) {
    return {
      buffer: null,
      error: `Document exceeds maximum allowed size of ${Math.round(maxBytes / (1024 * 1024))} MiB.`,
    };
  }
  return { buffer: Buffer.from(ab) };
}

export interface RedactedIdentityData {
  name: string | null;
  id_last4: string | null;
  has_id_number: boolean;
}

/**
 * Extracts only minimally necessary review data from OCR text.
 * Complete 12-digit Aadhaar numbers are NEVER persisted or returned; only the
 * masked last-4 form (`XXXX-XXXX-1234`) is retained for reviewer comparison.
 */
export function redactExtractedIdentity(text: string): RedactedIdentityData {
  const safeText = typeof text === "string" ? text : "";
  const idMatch = safeText.match(/\b(\d{4})[\s-]?(\d{4})[\s-]?(\d{4})\b/);
  const last4 = idMatch?.[3] ?? null;
  const maskedId = last4 ? `XXXX-XXXX-${last4}` : null;

  const nameMatch =
    safeText.match(/(?:Name|नाम)[:\s]*([A-Za-z][A-Za-z\s]{1,60})/i) ||
    safeText.match(/^([A-Z][A-Z\s]{3,40})$/m);

  let extractedName = nameMatch?.[1]?.replace(/\s+/g, " ").trim() || null;
  if (extractedName) {
    // Strip any accidental 12-digit ID numbers from the parsed name line
    extractedName = extractedName
      .replace(/\b\d{4}[\s-]?\d{4}[\s-]?\d{4}\b/g, "")
      .replace(/\s+/g, " ")
      .trim()
      .slice(0, 80) || null;
  }

  return {
    name: extractedName,
    id_last4: maskedId,
    has_id_number: Boolean(last4),
  };
}
