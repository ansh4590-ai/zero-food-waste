import { useState, useEffect } from "react";
import { Card, CardContent, CardDescription, CardHeader, CardTitle, CardFooter } from "../components/ui/card";
import { Button } from "../components/ui/button";
import { Input } from "../components/ui/input";
import { Label } from "../components/ui/label";
import { ShieldCheck, Upload, AlertCircle, Clock, CheckCircle2, Brain, Loader2, Trash2, Lock } from "lucide-react";
import { useNavigate } from "react-router-dom";
import { toast } from "sonner";
import { supabase, isValidSupabaseId } from "../lib/supabase";
import { useAuthStore } from "../store";
import { API_BASE } from "../lib/constants";
import type { KycResult } from "../lib/kycEngine";

const ALLOWED_KYC_MIME_TYPES = ["image/jpeg", "image/png", "image/webp"];
const MAX_KYC_BYTES = 5 * 1024 * 1024; // 5 MiB

export default function Verification() {
  const { user } = useAuthStore();
  const navigate = useNavigate();
  
  const [status, setStatus] = useState<string>("unset");
  const [rejectionReason, setRejectionReason] = useState<string | null>(null);
  const [isLoading, setIsLoading] = useState(true);
  const [isSubmitting, setIsSubmitting] = useState(false);
  const [isDeletingDocs, setIsDeletingDocs] = useState(false);
  const [isWithdrawing, setIsWithdrawing] = useState(false);
  const [hasStoredDocs, setHasStoredDocs] = useState(false);
  const [privacyConsent, setPrivacyConsent] = useState(false);
  const [kycResult, setKycResult] = useState<KycResult | null>(null);
  const [processingStage, setProcessingStage] = useState<string>("");

  // Form references (minimized to required ID photo + live selfie)
  const [aadhaarFile, setAadhaarFile] = useState<File | null>(null);
  const [selfieFile, setSelfieFile] = useState<File | null>(null);

  useEffect(() => {
    if (!user || !isValidSupabaseId(user.id)) return;
    
    const fetchStatus = async () => {
      try {
        const { data, error } = await supabase
          .from("profiles")
          .select("verification_status, verification_rejection_reason, kyc_score, face_match_score, kyc_auto_status, documents")
          .eq("id", user.id)
          .single();
          
        if (error) throw error;
        
        setStatus(data.verification_status || "unset");
        setRejectionReason(data.verification_rejection_reason);
        const docsObj = (data.documents || {}) as Record<string, unknown>;
        setHasStoredDocs(Boolean(docsObj.aadhaar || docsObj.selfie || docsObj.pan));
        if (data.kyc_score != null || data.face_match_score != null || data.kyc_auto_status) {
          setKycResult({
            kyc_score: data.kyc_score ?? null,
            face_match_score: data.face_match_score ?? null,
            auto_status: data.kyc_auto_status ?? 'pending',
          });
        }
      } catch (e: unknown) {
        /* Silenced for security */
      } finally {
        setIsLoading(false);
      }
    };
    
    fetchStatus();
  }, [user]);

  const uploadDocument = async (file: File | null, type: string) => {
    if (!file) return null;
    if (!user || !isValidSupabaseId(user.id)) throw new Error("User strictly required for upload");

    if (file.size === 0 || file.size > MAX_KYC_BYTES) {
      throw new Error(`File size must be under 5 MiB for ${type}`);
    }
    if (!ALLOWED_KYC_MIME_TYPES.includes(file.type)) {
      throw new Error(`Only JPEG, PNG, or WebP images are accepted for ${type}`);
    }

    const extMap: Record<string, string> = {
      "image/jpeg": "jpg",
      "image/png": "png",
      "image/webp": "webp",
    };
    const fileExt = extMap[file.type] || "jpg";
    const filePath = `verification/${user.id}/${type}_${Date.now()}.${fileExt}`;

    const { error: uploadError } = await supabase.storage
      .from("identity_docs")
      .upload(filePath, file, { contentType: file.type });

    if (uploadError) {
      throw new Error(uploadError.message);
    }

    return filePath;
  };

  const handleDeleteStoredDocs = async () => {
    if (isDeletingDocs) return;
    setIsDeletingDocs(true);
    try {
      const session = (await supabase.auth.getSession()).data.session;
      if (!session) throw new Error("Please sign in again.");
      const res = await fetch(`${API_BASE}/kyc/documents`, {
        method: "DELETE",
        headers: { Authorization: `Bearer ${session.access_token}` },
      });
      const data = await res.json().catch(() => null);
      if (!res.ok) throw new Error(data?.error || "Failed to remove stored documents.");
      setHasStoredDocs(false);
      toast.success("Stored ID images and extracted metadata have been permanently erased.");
    } catch (err: unknown) {
      toast.error((err as Error).message || "Could not delete documents.");
    } finally {
      setIsDeletingDocs(false);
    }
  };

  const handleWithdrawPending = async () => {
    if (isWithdrawing) return;
    setIsWithdrawing(true);
    try {
      const session = (await supabase.auth.getSession()).data.session;
      if (!session) throw new Error("Please sign in again.");
      const res = await fetch(`${API_BASE}/kyc/withdraw`, {
        method: "POST",
        headers: { Authorization: `Bearer ${session.access_token}` },
      });
      const data = await res.json().catch(() => null);
      if (!res.ok) throw new Error(data?.error || "Failed to withdraw pending verification.");
      setStatus("unset");
      setHasStoredDocs(false);
      setKycResult(null);
      setAadhaarFile(null);
      setSelfieFile(null);
      setPrivacyConsent(false);
      toast.success("Pending KYC application withdrawn and documents removed.");
    } catch (err: unknown) {
      toast.error((err as Error).message || "Could not withdraw verification request.");
    } finally {
      setIsWithdrawing(false);
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!user || !isValidSupabaseId(user.id)) return;
    if (isSubmitting) return;
    
    if (!aadhaarFile || !selfieFile) {
      toast.error("Identity photo and live selfie are mandatory for verification.");
      return;
    }
    if (!privacyConsent) {
      toast.error("Please review and confirm the data handling notice before submitting.");
      return;
    }

    setIsSubmitting(true);
    try {
      // ── Stage 1: Upload Documents ─────────────────────────────────────────
      setProcessingStage("Uploading to encrypted private storage...");
      const aadhaarPath = await uploadDocument(aadhaarFile, 'aadhaar');
      const selfiePath = await uploadDocument(selfieFile, 'selfie');

      // ── Stage 2: Save metadata to profile ─────────────────────────────────
      setProcessingStage("Saving verification submission...");
      const { error } = await supabase
        .from("profiles")
        .update({
          documents: {
            aadhaar: aadhaarPath,
            selfie: selfiePath,
          },
          verification_status: "pending",
          kyc_submitted_at: new Date().toISOString(),
        })
        .eq("id", user.id);

      if (error) throw error;

      // ── Stage 3: Server-side Verification Engine ──────────────────────────
      setProcessingStage("Running secure verification checks...");
      const session = (await supabase.auth.getSession()).data.session;
      if (session) {
        try {
          const res = await fetch(`${API_BASE}/kyc-verify`, {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              Authorization: `Bearer ${session.access_token}`,
            },
            body: JSON.stringify({
              aadhaar_path: aadhaarPath,
              selfie_path: selfiePath,
            }),
          });
          if (res.ok) {
            const data = await res.json();
            if (data.success) {
              setKycResult({
                kyc_score: data.kyc_score ?? null,
                face_match_score: data.face_match_score ?? null,
                auto_status: data.auto_status ?? "manual_review",
              });
            }
          } else {
            const errBody = await res.json().catch(() => null);
            if (errBody?.error) toast.warning(errBody.error);
          }
        } catch (verifyErr) {
          console.warn("KYC server processing queued:", verifyErr);
        }
      }

      setHasStoredDocs(true);
      // KYC approval is handled server-side/admin only. Always show pending status.
      setStatus("pending");
      toast.success("Documents submitted securely! Our team will review your profile.", {
        duration: 4000,
      });
      window.scrollTo(0, 0);
    } catch (error: unknown) {
      toast.error((error as Error).message || "An error occurred during submission.");
    } finally {
      setIsSubmitting(false);
      setProcessingStage("");
    }
  };

  if (isLoading) return (
    <div className="flex justify-center items-center p-12 min-h-[60vh]">
      <div className="flex flex-col items-center gap-3">
        <Loader2 className="h-8 w-8 animate-spin text-blue-600" />
        <span className="text-sm text-muted-foreground">Loading verification status…</span>
      </div>
    </div>
  );

  return (
    <div className="max-w-3xl mx-auto px-4 py-12">
      <div className="mb-8 text-center max-w-xl mx-auto">
        <div className="relative inline-block mb-4">
          <ShieldCheck className="h-12 w-12 text-blue-600 mx-auto border-4 border-blue-50 rounded-full p-1 bg-card text-card-foreground" />
          <Brain className="h-5 w-5 text-violet-500 absolute -top-1 -right-1 bg-card rounded-full p-0.5" />
        </div>
        <h1 className="text-3xl font-extrabold text-foreground tracking-tight">Smart Identity Verification</h1>
        <p className="mt-3 text-lg text-gray-500">
          An administrator reviews your identity document and selfie before approving your account.
        </p>
      </div>

      {/* ──── APPROVED BANNER ──── */}
      {status === 'approved' && (
        <Card className="border-emerald-200 dark:border-emerald-700 bg-emerald-50 dark:bg-emerald-950/30 shadow-sm mb-8 overflow-hidden relative">
          <div className="absolute top-0 left-0 w-1 h-full bg-emerald-500" />
          <CardContent className="flex flex-col sm:flex-row items-center justify-between p-6 sm:p-8 gap-6">
            <div className="flex items-start gap-4">
              <CheckCircle2 className="w-8 h-8 text-emerald-600 shrink-0 mt-1" />
              <div>
                <h3 className="text-xl font-bold text-emerald-900 dark:text-emerald-200 mb-1">Identity Verified</h3>
                <p className="text-emerald-700 dark:text-emerald-400 leading-relaxed max-w-lg">
                  Your identity has been successfully verified. You now have full access to the logistics platform.
                </p>
                {kycResult && (
                  <div className="flex gap-4 mt-3">
                    <span className="text-xs bg-emerald-100 dark:bg-emerald-900/50 text-emerald-800 dark:text-emerald-300 px-2.5 py-1 rounded-full font-medium">
                      KYC Score: {kycResult.kyc_score ?? '—'}/100
                    </span>
                    <span className="text-xs bg-emerald-100 dark:bg-emerald-900/50 text-emerald-800 dark:text-emerald-300 px-2.5 py-1 rounded-full font-medium">
                      Face Match: {kycResult.face_match_score != null ? `${kycResult.face_match_score.toFixed(1)}%` : 'Manual Review'}
                    </span>
                  </div>
                )}
              </div>
            </div>
            <div className="flex flex-col sm:flex-row gap-2 w-full sm:w-auto">
              {hasStoredDocs && (
                <Button
                  type="button"
                  variant="outline"
                  disabled={isDeletingDocs}
                  onClick={handleDeleteStoredDocs}
                  className="border-emerald-300 text-emerald-800 hover:bg-emerald-100"
                >
                  {isDeletingDocs ? <Loader2 className="w-4 h-4 animate-spin mr-1.5" /> : <Trash2 className="w-4 h-4 mr-1.5" />}
                  Erase Stored ID Photos
                </Button>
              )}
              <Button variant="outline" className="w-full sm:w-auto bg-card text-card-foreground border-emerald-200 text-emerald-800 hover:bg-emerald-100" onClick={() => navigate('/dashboard')}>
                Go to Dashboard
              </Button>
            </div>
          </CardContent>
        </Card>
      )}

      {/* ──── PENDING REVIEW BANNER ──── */}
      {status === 'pending' && (
        <Card className="border-amber-200 dark:border-amber-700 bg-amber-50 dark:bg-amber-950/30 shadow-sm mb-8 overflow-hidden relative">
          <div className="absolute top-0 left-0 w-1 h-full bg-amber-400" />
          <CardContent className="flex flex-col sm:flex-row items-center justify-between p-6 sm:p-8 gap-6">
            <div className="flex items-start gap-4">
              <Clock className="w-8 h-8 text-amber-600 shrink-0 mt-1" />
              <div>
                <h3 className="text-xl font-bold text-amber-900 dark:text-amber-200 mb-1">Under AI + Human Review</h3>
                <p className="text-amber-700 dark:text-amber-400 leading-relaxed max-w-lg">
                  Your documents are waiting for an administrator to review them.
                  This typically takes less than 24 hours.
                </p>
                {kycResult && (
                  <div className="flex flex-wrap gap-3 mt-3">
                    <span className="text-xs bg-amber-100 dark:bg-amber-900/50 text-amber-800 dark:text-amber-300 px-2.5 py-1 rounded-full font-medium">
                      KYC Score: {kycResult.kyc_score ?? '—'}/100
                    </span>
                    <span className="text-xs bg-amber-100 dark:bg-amber-900/50 text-amber-800 dark:text-amber-300 px-2.5 py-1 rounded-full font-medium">
                      Face Match: {kycResult.face_match_score != null ? `${kycResult.face_match_score.toFixed(1)}%` : 'Manual Review'}
                    </span>
                    <span className={`text-xs px-2.5 py-1 rounded-full font-medium ${
                      kycResult.auto_status === 'manual_review' 
                        ? 'bg-violet-100 dark:bg-violet-900/50 text-violet-800 dark:text-violet-300' 
                        : 'bg-red-100 dark:bg-red-900/50 text-red-800 dark:text-red-300'
                    }`}>
                      {kycResult.auto_status === 'manual_review' ? '⏳ Queued for Review' : '⚠️ Flagged for Review'}
                    </span>
                  </div>
                )}
              </div>
            </div>
            <div className="flex flex-col sm:flex-row gap-2 w-full sm:w-auto">
              <Button
                type="button"
                variant="outline"
                disabled={isWithdrawing}
                onClick={handleWithdrawPending}
                className="w-full sm:w-auto border-amber-300 text-amber-800 hover:bg-amber-100"
              >
                {isWithdrawing ? <Loader2 className="w-4 h-4 animate-spin mr-1.5" /> : <Trash2 className="w-4 h-4 mr-1.5" />}
                Withdraw &amp; Replace
              </Button>
              <Button variant="outline" className="w-full sm:w-auto bg-card text-card-foreground border-amber-200 text-amber-800 hover:bg-amber-100" onClick={() => navigate('/dashboard')}>
                Return to Dashboard
              </Button>
            </div>
          </CardContent>
        </Card>
      )}

      {/* ──── REJECTED BANNER ──── */}
      {status === 'rejected' && (
        <Card className="border-red-200 dark:border-red-800 bg-red-50 dark:bg-red-950/30 shadow-sm mb-8 overflow-hidden relative">
          <div className="absolute top-0 left-0 w-1 h-full bg-red-500" />
          <CardContent className="p-6 sm:p-8 flex items-start gap-4">
            <AlertCircle className="w-8 h-8 text-red-600 shrink-0 mt-1" />
            <div className="flex-1">
              <h3 className="text-xl font-bold text-red-900 dark:text-red-200 mb-1">Verification Unsuccessful</h3>
              <p className="text-red-700 dark:text-red-400 mb-4">{rejectionReason || "Your documents could not be verified. Please try uploading again with clearer photos."}</p>
              {kycResult && (
                <div className="flex gap-3 mb-4">
                  <span className="text-xs bg-red-100 dark:bg-red-900/50 text-red-800 dark:text-red-300 px-2.5 py-1 rounded-full font-medium">
                    Score: {kycResult.kyc_score ?? '—'}/100
                  </span>
                  <span className="text-xs bg-red-100 dark:bg-red-900/50 text-red-800 dark:text-red-300 px-2.5 py-1 rounded-full font-medium">
                    Face Match: {kycResult.face_match_score != null ? `${kycResult.face_match_score.toFixed(1)}%` : 'Manual Review'}
                  </span>
                </div>
              )}
              <div className="flex flex-wrap gap-2">
                <Button
                  onClick={() => {
                    setPrivacyConsent(false);
                    setAadhaarFile(null);
                    setSelfieFile(null);
                    setStatus('unset');
                  }}
                  variant="destructive"
                  className="shadow-sm font-medium"
                >
                  Re-upload Documents
                </Button>
                {hasStoredDocs && (
                  <Button
                    type="button"
                    variant="outline"
                    disabled={isDeletingDocs}
                    onClick={handleDeleteStoredDocs}
                    className="border-red-300 text-red-700 hover:bg-red-100"
                  >
                    {isDeletingDocs ? <Loader2 className="w-4 h-4 animate-spin mr-1.5" /> : <Trash2 className="w-4 h-4 mr-1.5" />}
                    Erase Stored ID Photos
                  </Button>
                )}
              </div>
            </div>
          </CardContent>
        </Card>
      )}

      {/* ──── UPLOAD FORM ──── */}
      {status === 'unset' && (
        <Card className="shadow-lg border-border rounded-2xl overflow-hidden">
          <form onSubmit={handleSubmit}>
            <CardHeader className="bg-muted/50 border-b border-border">
              <CardTitle className="text-xl flex items-center gap-2">
                <Brain className="h-5 w-5 text-violet-500" />
                Upload Documents
              </CardTitle>
              <CardDescription>All uploads are encrypted. Our AI engine scores your documents in real-time for faster verification.</CardDescription>
            </CardHeader>
            <CardContent className="space-y-8 p-6 sm:p-8">
              {/* Identity ID Photo (minimized: no PAN or redundant docs collected) */}
              <div className="space-y-3">
                <Label className="text-base font-semibold text-foreground">1. Identity Document (Front)<span className="text-red-500">*</span></Label>
                <p className="text-sm text-gray-500 -mt-1">JPEG, PNG, or WebP photo (max 5 MiB). Full 12-digit ID numbers are never retained — only the masked last 4 digits are kept.</p>
                <div className="relative group">
                  <Input 
                    type="file" 
                    accept="image/jpeg,image/png,image/webp" 
                    onChange={(e) => setAadhaarFile(e.target.files?.[0] || null)}
                    className="h-16 pt-5 cursor-pointer file:mr-4 file:py-2 file:px-4 file:rounded-full file:border-0 file:text-sm file:font-semibold file:bg-blue-50 file:text-blue-700 hover:file:bg-blue-100"
                    required
                  />
                </div>
              </div>

              {/* Selfie */}
              <div className="space-y-3 pt-2">
                <Label className="text-base font-semibold text-foreground">2. Recent Selfie<span className="text-red-500">*</span></Label>
                <p className="text-sm text-gray-500 -mt-1">JPEG, PNG, or WebP photo (max 5 MiB) for face comparison against your ID photo.</p>
                <div className="relative group">
                  <Input 
                    type="file" 
                    accept="image/jpeg,image/png,image/webp" capture="user"
                    onChange={(e) => setSelfieFile(e.target.files?.[0] || null)}
                    className="h-16 pt-5 cursor-pointer file:mr-4 file:py-2 file:px-4 file:rounded-full file:border-0 file:text-sm file:font-semibold file:bg-blue-50 file:text-blue-700 hover:file:bg-blue-100"
                    required
                  />
                </div>
              </div>

              {/* Data Minimization, Retention & Synthetic-ID Disclosure */}
              <div className="bg-amber-50 dark:bg-amber-950/20 border border-amber-200 dark:border-amber-800 rounded-xl p-4 space-y-2.5">
                <div className="flex items-start gap-3">
                  <Lock className="h-5 w-5 text-amber-600 shrink-0 mt-0.5" />
                  <div className="text-xs text-amber-900 dark:text-amber-200 leading-relaxed space-y-1">
                    <p className="font-semibold">Privacy, Retention & Demo Environment Notice</p>
                    <p>
                      Only masked ID identifiers (last 4 digits) are stored for human review; admin access is audited, and raw uploaded files are automatically purged after review retention (24h post-approval / 7d post-rejection), or you may erase them anytime after review.
                    </p>
                    <p className="font-medium">
                      For demo or portfolio deployments, use synthetic or masked sample ID images rather than real government Aadhaar cards.
                    </p>
                  </div>
                </div>
                <label className="flex items-start gap-2.5 pt-1 text-xs text-foreground cursor-pointer">
                  <input
                    type="checkbox"
                    checked={privacyConsent}
                    onChange={(e) => setPrivacyConsent(e.target.checked)}
                    className="mt-0.5 rounded border-border"
                    required
                  />
                  <span>
                    I understand the data retention policy and confirm these documents are authorized or synthetic test media.
                  </span>
                </label>
              </div>

              {/* AI Engine Info */}
              <div className="bg-violet-50 dark:bg-violet-950/20 border border-violet-200 dark:border-violet-800 rounded-xl p-4">
                <div className="flex items-start gap-3">
                  <Brain className="h-5 w-5 text-violet-600 shrink-0 mt-0.5" />
                  <div>
                    <h4 className="text-sm font-semibold text-violet-900 dark:text-violet-200">Smart KYC Engine</h4>
                    <p className="text-xs text-violet-700 dark:text-violet-400 mt-1 leading-relaxed">
                      Automated checks can help the reviewer compare your photos. An administrator makes the final decision.
                    </p>
                  </div>
                </div>
              </div>
            </CardContent>
            <CardFooter className="bg-muted/50 border-t border-border p-6 flex justify-end gap-3">
              <Button type="button" variant="ghost" onClick={() => navigate('/dashboard')}>Cancel</Button>
              <Button type="submit" size="lg" disabled={isSubmitting} className="rounded-full px-8 shadow-sm min-w-[220px]">
                {isSubmitting ? (
                  <span className="flex items-center gap-2">
                    <Loader2 className="w-4 h-4 animate-spin" />
                    {processingStage || "Processing..."}
                  </span>
                ) : (
                  <><Upload className="w-4 h-4 mr-2" /> Submit for AI Verification</>
                )}
              </Button>
            </CardFooter>
          </form>
        </Card>
      )}
    </div>
  );
}
