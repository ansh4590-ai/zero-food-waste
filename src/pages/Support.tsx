import { useState, useEffect, useRef } from "react";
import {
  ShieldCheck,
  User,
  LifeBuoy,
  MapPin,
  Truck,
  AlertOctagon,
  HeartHandshake,
  Send,
  Mail,
  CheckCircle2,
  AlertCircle,
  Loader2,
} from "lucide-react";
import { Button } from "../components/ui/button";
import { useAuthStore } from "../store";
import { supabase } from "../lib/supabase";
import { API_BASE } from "../lib/constants";
import { toast } from "sonner";

type SupportCategory =
  | ""
  | "Account Access"
  | "Delivery Tracking"
  | "Safety Incident"
  | "General Feedback";

type SupportSeverity = "normal" | "high" | "critical";

interface HelpTopicConfig {
  label: string;
  category: Exclude<SupportCategory, "">;
  severity: SupportSeverity;
  subject: string;
}

const ACCOUNT_TOPICS: HelpTopicConfig[] = [
  {
    label: "Login & auth issues",
    category: "Account Access",
    severity: "normal",
    subject: "Login & authentication issue",
  },
  {
    label: "Updating business profile",
    category: "Account Access",
    severity: "normal",
    subject: "Updating business profile",
  },
  {
    label: "Verification KYC help",
    category: "Account Access",
    severity: "normal",
    subject: "KYC verification assistance",
  },
];

const DONATION_TOPICS: HelpTopicConfig[] = [
  {
    label: "How to list surplus food",
    category: "General Feedback",
    severity: "normal",
    subject: "Listing surplus food question",
  },
  {
    label: "Uploading image errors",
    category: "General Feedback",
    severity: "normal",
    subject: "Food image upload error",
  },
  {
    label: "Pickup time coordination",
    category: "Delivery Tracking",
    severity: "normal",
    subject: "Pickup time coordination",
  },
];

const VOLUNTEER_TOPICS: HelpTopicConfig[] = [
  {
    label: "Task claiming / bugs",
    category: "Delivery Tracking",
    severity: "normal",
    subject: "Volunteer task claiming issue",
  },
  {
    label: "QR camera scanning help",
    category: "Delivery Tracking",
    severity: "normal",
    subject: "QR verification scanner help",
  },
  {
    label: "Map dropoff routing problems",
    category: "Delivery Tracking",
    severity: "normal",
    subject: "Map dropoff routing problem",
  },
];

const RECEIVER_TOPICS: HelpTopicConfig[] = [
  {
    label: "Request mismatch / food issues",
    category: "Safety Incident",
    severity: "high",
    subject: "Food request mismatch or quality issue",
  },
  {
    label: "Investigating delivery delays",
    category: "Delivery Tracking",
    severity: "normal",
    subject: "Delivery delay investigation",
  },
  {
    label: "Eligibility tier support",
    category: "Account Access",
    severity: "normal",
    subject: "Receiver eligibility support",
  },
];

const SAFETY_TOPICS: HelpTopicConfig[] = [
  {
    label: "Report suspicious behavior",
    category: "Safety Incident",
    severity: "high",
    subject: "Suspicious behavior safety report",
  },
  {
    label: "Report fake user profiles",
    category: "Safety Incident",
    severity: "high",
    subject: "Fake user profile report",
  },
  {
    label: "Critical food safety concern",
    category: "Safety Incident",
    severity: "critical",
    subject: "Critical food safety concern",
  },
];

const TOPIC_CARD_CLASSES =
  "flex items-center gap-2 w-full text-left rounded-lg px-2 py-1 -mx-2 group-hover:text-gray-900 dark:group-hover:text-gray-300 hover:bg-[#2f6f57]/10 transition-colors cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[#2f6f57]";

export default function Support() {
  const { user } = useAuthStore();

  const [name, setName] = useState(user?.fullName || "");
  const [email, setEmail] = useState(user?.email || "");
  const [category, setCategory] = useState<SupportCategory>("");
  const [severity, setSeverity] = useState<SupportSeverity>("normal");
  const [subject, setSubject] = useState("");
  const [description, setDescription] = useState("");

  const [submitting, setSubmitting] = useState(false);
  const [formError, setFormError] = useState<string | null>(null);
  const [submittedTicket, setSubmittedTicket] = useState<{
    id: string;
    category: string;
    severity: SupportSeverity;
  } | null>(null);

  const formCardRef = useRef<HTMLDivElement | null>(null);
  const descriptionRef = useRef<HTMLTextAreaElement | null>(null);

  // Pre-fill signed-in user identity without clobbering manual edits
  useEffect(() => {
    if (user?.fullName && !name) {
      setName(user.fullName);
    }
    if (user?.email && !email) {
      setEmail(user.email);
    }
  }, [user, name, email]);

  const handleSelectTopic = (topic: HelpTopicConfig) => {
    setCategory(topic.category);
    setSeverity(topic.severity);
    setSubject(topic.subject);
    setFormError(null);
    setSubmittedTicket(null);

    formCardRef.current?.scrollIntoView({ behavior: "smooth", block: "center" });
    setTimeout(() => {
      descriptionRef.current?.focus();
    }, 220);
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setFormError(null);
    setSubmittedTicket(null);

    const trimmedName = name.trim();
    const trimmedEmail = email.trim();
    const trimmedDesc = description.trim();

    if (trimmedName.length < 2) {
      setFormError("Please enter your name (at least 2 characters).");
      return;
    }
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(trimmedEmail)) {
      setFormError("Please enter a valid email address.");
      return;
    }
    if (!category) {
      setFormError("Please select an issue type.");
      return;
    }
    if (trimmedDesc.length < 10) {
      setFormError("Please describe the issue in at least 10 characters.");
      return;
    }

    setSubmitting(true);
    try {
      const {
        data: { session },
      } = await supabase.auth.getSession();

      const headers: Record<string, string> = {
        "Content-Type": "application/json",
      };
      if (session?.access_token) {
        headers.Authorization = `Bearer ${session.access_token}`;
      }

      const response = await fetch(`${API_BASE}/support/report`, {
        method: "POST",
        headers,
        body: JSON.stringify({
          name: trimmedName,
          email: trimmedEmail,
          category,
          severity,
          subject: subject.trim(),
          description: trimmedDesc,
        }),
      });

      const payload = (await response.json().catch(() => ({}))) as {
        ticketId?: string;
        error?: string;
      };

      if (!response.ok || !payload.ticketId) {
        const msg = payload.error || "Unable to submit report right now.";
        setFormError(msg);
        toast.error(msg);
        return;
      }

      setSubmittedTicket({
        id: payload.ticketId,
        category,
        severity,
      });
      setSubject("");
      setDescription("");
      setSeverity("normal");
      toast.success("Support report submitted. Our team has logged your request.");
    } catch (err) {
      const msg = err instanceof Error ? err.message : "Network error submitting support request.";
      setFormError(msg);
      toast.error(msg);
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div className="bg-gray-50 dark:bg-[#0f1111] pt-12 pb-12 text-gray-900 dark:text-gray-100 transition-colors duration-300">
      <div className="max-w-6xl mx-auto px-6">
        
        {/* Header */}
        <div className="text-center mb-16">
          <div className="inline-flex items-center justify-center w-16 h-16 rounded-2xl bg-[#2f6f57]/10 mb-6 border border-[#2f6f57]/20">
            <LifeBuoy className="w-8 h-8 text-[#2f6f57]" />
          </div>
          <h1 className="text-4xl md:text-5xl font-bold tracking-tight text-gray-900 dark:text-white mb-4">
            Support Center
          </h1>
          <p className="text-lg text-gray-600 dark:text-gray-400 max-w-2xl mx-auto">
            Need help? We’re here to assist with donations, deliveries, app bugs, and critical account security issues.
          </p>
        </div>

        {/* Content */}
        <div className="grid grid-cols-1 lg:grid-cols-3 gap-12">
          
          <div className="lg:col-span-2 space-y-6">
             <div className="grid grid-cols-1 md:grid-cols-2 gap-6">

                {/* Account Help */}
                <div className="bg-white dark:bg-[#171a1a] rounded-2xl p-6 border border-gray-200 dark:border-gray-800 shadow-sm hover:shadow-md transition-shadow cursor-default group">
                   <div className="flex items-center gap-3 mb-4 text-[#2f6f57]">
                     <User className="w-5 h-5" />
                     <h2 className="text-lg font-bold text-gray-900 dark:text-white">A. Account Help</h2>
                   </div>
                   <ul className="space-y-1.5 text-sm text-gray-600 dark:text-gray-400">
                     {ACCOUNT_TOPICS.map((topic) => (
                       <li key={topic.label}>
                         <button
                           type="button"
                           onClick={() => handleSelectTopic(topic)}
                           className={TOPIC_CARD_CLASSES}
                         >
                           <span className="w-1 h-1 rounded-full bg-gray-300 dark:bg-gray-700 shrink-0" />
                           <span>{topic.label}</span>
                         </button>
                       </li>
                     ))}
                   </ul>
                </div>

                {/* Donation Help */}
                <div className="bg-white dark:bg-[#171a1a] rounded-2xl p-6 border border-gray-200 dark:border-gray-800 shadow-sm hover:shadow-md transition-shadow cursor-default group">
                   <div className="flex items-center gap-3 mb-4 text-[#2f6f57]">
                     <HeartHandshake className="w-5 h-5" />
                     <h2 className="text-lg font-bold text-gray-900 dark:text-white">B. Donation Help</h2>
                   </div>
                   <ul className="space-y-1.5 text-sm text-gray-600 dark:text-gray-400">
                     {DONATION_TOPICS.map((topic) => (
                       <li key={topic.label}>
                         <button
                           type="button"
                           onClick={() => handleSelectTopic(topic)}
                           className={TOPIC_CARD_CLASSES}
                         >
                           <span className="w-1 h-1 rounded-full bg-gray-300 dark:bg-gray-700 shrink-0" />
                           <span>{topic.label}</span>
                         </button>
                       </li>
                     ))}
                   </ul>
                </div>

                {/* Volunteer Help */}
                <div className="bg-white dark:bg-[#171a1a] rounded-2xl p-6 border border-gray-200 dark:border-gray-800 shadow-sm hover:shadow-md transition-shadow cursor-default group">
                   <div className="flex items-center gap-3 mb-4 text-[#2f6f57]">
                     <Truck className="w-5 h-5" />
                     <h2 className="text-lg font-bold text-gray-900 dark:text-white">C. Volunteer Help</h2>
                   </div>
                   <ul className="space-y-1.5 text-sm text-gray-600 dark:text-gray-400">
                     {VOLUNTEER_TOPICS.map((topic) => (
                       <li key={topic.label}>
                         <button
                           type="button"
                           onClick={() => handleSelectTopic(topic)}
                           className={TOPIC_CARD_CLASSES}
                         >
                           <span className="w-1 h-1 rounded-full bg-gray-300 dark:bg-gray-700 shrink-0" />
                           <span>{topic.label}</span>
                         </button>
                       </li>
                     ))}
                   </ul>
                </div>

                {/* Receiver Help */}
                <div className="bg-white dark:bg-[#171a1a] rounded-2xl p-6 border border-gray-200 dark:border-gray-800 shadow-sm hover:shadow-md transition-shadow cursor-default group">
                   <div className="flex items-center gap-3 mb-4 text-[#2f6f57]">
                     <MapPin className="w-5 h-5" />
                     <h2 className="text-lg font-bold text-gray-900 dark:text-white">D. Receiver Help</h2>
                   </div>
                   <ul className="space-y-1.5 text-sm text-gray-600 dark:text-gray-400">
                     {RECEIVER_TOPICS.map((topic) => (
                       <li key={topic.label}>
                         <button
                           type="button"
                           onClick={() => handleSelectTopic(topic)}
                           className={TOPIC_CARD_CLASSES}
                         >
                           <span className="w-1 h-1 rounded-full bg-gray-300 dark:bg-gray-700 shrink-0" />
                           <span>{topic.label}</span>
                         </button>
                       </li>
                     ))}
                   </ul>
                </div>

                {/* Safety & Abuse */}
                <div className="md:col-span-2 bg-red-50 dark:bg-red-950/10 rounded-2xl p-6 border border-red-200 dark:border-red-900/30 shadow-sm hover:shadow-md transition-shadow cursor-default group">
                   <div className="flex items-center gap-3 mb-2 text-red-600 dark:text-red-500">
                     <AlertOctagon className="w-5 h-5" />
                     <h2 className="text-lg font-bold text-red-900 dark:text-red-300">E. Safety & Abuse Reporting</h2>
                   </div>
                   <p className="text-xs text-red-700/80 dark:text-red-300/80 mb-4">
                     Select a safety concern below to pre-fill a priority incident report and alert platform administrators immediately.
                   </p>
                   <ul className="grid grid-cols-1 md:grid-cols-3 gap-2 text-sm text-red-800 dark:text-red-400 font-medium">
                     {SAFETY_TOPICS.map((topic) => (
                       <li key={topic.label}>
                         <button
                           type="button"
                           onClick={() => handleSelectTopic(topic)}
                           className={`flex items-center gap-2 w-full text-left rounded-xl px-3 py-2 border transition-colors cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-red-500 ${
                             subject === topic.subject && category === topic.category
                               ? "bg-red-100 dark:bg-red-900/40 border-red-400 dark:border-red-700"
                               : "border-transparent hover:bg-red-100/70 dark:hover:bg-red-900/20 hover:underline"
                           }`}
                         >
                           <span>→</span>
                           <span>{topic.label}</span>
                         </button>
                       </li>
                     ))}
                   </ul>
                </div>

             </div>
          </div>

          {/* Contact Direct & Form */}
          <div className="flex flex-col gap-6">

             {/* F. Contact Options Card */}
             <div
               ref={formCardRef}
               className="bg-white dark:bg-[#171a1a] rounded-2xl p-6 md:p-8 border border-gray-200 dark:border-gray-800 shadow-xl dark:shadow-[0_20px_50px_rgba(0,0,0,0.3)]"
             >
                <div className="flex items-center gap-3 mb-6">
                  <Mail className="w-5 h-5 text-[#2f6f57]" />
                  <h2 className="text-xl font-bold text-gray-900 dark:text-white">F. Direct Contact</h2>
                </div>
                <div className="mb-8">
                  <p className="text-xs text-gray-500 font-bold uppercase tracking-widest mb-1">Founder / CEO</p>
                  <p className="font-semibold text-gray-900 dark:text-white text-lg">Ansh Maheshwari</p>
                  <a href="mailto:anshmaheshwari2005@gmail.com" className="text-sm font-medium text-[#2f6f57] hover:underline mt-1 block w-fit font-mono">anshmaheshwari2005@gmail.com</a>
                </div>

                <div className="border-t border-gray-100 dark:border-white/5 pt-6">
                  <div className="flex items-center justify-between gap-2 mb-4">
                    <p className="text-xs text-gray-500 font-bold uppercase tracking-widest">Quick Form</p>
                    {category === "Safety Incident" && (
                      <span className="inline-flex items-center gap-1 rounded-full bg-red-100 dark:bg-red-950/60 px-2.5 py-0.5 text-[11px] font-semibold text-red-700 dark:text-red-300 border border-red-200 dark:border-red-900/50">
                        <AlertOctagon className="w-3 h-3" />
                        Priority Safety Report
                      </span>
                    )}
                  </div>

                  {submittedTicket && (
                    <div
                      role="status"
                      className="mb-4 rounded-xl border border-emerald-200 dark:border-emerald-900/50 bg-emerald-50 dark:bg-emerald-950/30 p-3.5 text-sm text-emerald-900 dark:text-emerald-200 flex items-start gap-2.5"
                    >
                      <CheckCircle2 className="w-4 h-4 mt-0.5 shrink-0 text-emerald-600 dark:text-emerald-400" />
                      <div>
                        <p className="font-semibold">Report recorded ({submittedTicket.category})</p>
                        <p className="text-xs opacity-90 mt-0.5 font-mono">
                          Ticket ID: {submittedTicket.id.slice(0, 8)} · Priority: {submittedTicket.severity}
                        </p>
                      </div>
                    </div>
                  )}

                  {formError && (
                    <div
                      role="alert"
                      className="mb-4 rounded-xl border border-red-200 dark:border-red-900/50 bg-red-50 dark:bg-red-950/30 p-3 text-sm text-red-800 dark:text-red-200 flex items-start gap-2"
                    >
                      <AlertCircle className="w-4 h-4 mt-0.5 shrink-0" />
                      <span>{formError}</span>
                    </div>
                  )}

                  <form className="space-y-4" onSubmit={(e) => void handleSubmit(e)}>
                    <input
                      type="text"
                      placeholder="Your Name"
                      aria-label="Your Name"
                      value={name}
                      onChange={(e) => setName(e.target.value)}
                      required
                      className="w-full text-sm bg-gray-50 dark:bg-[#0A0C0C] border border-gray-200 dark:border-gray-800 rounded-xl px-4 py-3 focus:outline-none focus:ring-2 focus:ring-[#2f6f57]/50"
                    />
                    <input
                      type="email"
                      placeholder="Email Address"
                      aria-label="Email Address"
                      value={email}
                      onChange={(e) => setEmail(e.target.value)}
                      required
                      className="w-full text-sm bg-gray-50 dark:bg-[#0A0C0C] border border-gray-200 dark:border-gray-800 rounded-xl px-4 py-3 focus:outline-none focus:ring-2 focus:ring-[#2f6f57]/50"
                    />
                    <select
                      aria-label="Issue Type"
                      value={category}
                      onChange={(e) => {
                        const next = e.target.value as SupportCategory;
                        setCategory(next);
                        if (next === "Safety Incident" && severity === "normal") {
                          setSeverity("high");
                        }
                      }}
                      required
                      className="w-full text-sm font-medium bg-gray-50 dark:bg-[#0A0C0C] border border-gray-200 dark:border-gray-800 rounded-xl px-4 py-3 focus:outline-none focus:ring-2 focus:ring-[#2f6f57]/50 text-gray-700 dark:text-gray-200"
                    >
                      <option value="" disabled>
                        Select Issue Type
                      </option>
                      <option value="Account Access">Account Access</option>
                      <option value="Delivery Tracking">Delivery Tracking</option>
                      <option value="Safety Incident">Safety Incident</option>
                      <option value="General Feedback">General Feedback</option>
                    </select>

                    {category === "Safety Incident" && (
                      <select
                        aria-label="Urgency Level"
                        value={severity}
                        onChange={(e) => setSeverity(e.target.value as SupportSeverity)}
                        className="w-full text-sm font-medium bg-red-50/70 dark:bg-red-950/20 border border-red-200 dark:border-red-900/40 rounded-xl px-4 py-2.5 focus:outline-none focus:ring-2 focus:ring-red-500/50 text-red-900 dark:text-red-200"
                      >
                        <option value="high">High Priority — Safety / Abuse</option>
                        <option value="critical">Critical — Immediate Food Safety Threat</option>
                        <option value="normal">Standard Review</option>
                      </select>
                    )}

                    <input
                      type="text"
                      placeholder="Subject (optional)"
                      aria-label="Subject"
                      value={subject}
                      onChange={(e) => setSubject(e.target.value)}
                      maxLength={140}
                      className="w-full text-sm bg-gray-50 dark:bg-[#0A0C0C] border border-gray-200 dark:border-gray-800 rounded-xl px-4 py-2.5 focus:outline-none focus:ring-2 focus:ring-[#2f6f57]/50"
                    />

                    <textarea
                      ref={descriptionRef}
                      rows={3}
                      placeholder="Describe the issue neatly..."
                      aria-label="Issue description"
                      value={description}
                      onChange={(e) => setDescription(e.target.value)}
                      required
                      minLength={10}
                      maxLength={2000}
                      className="w-full resize-none text-sm bg-gray-50 dark:bg-[#0A0C0C] border border-gray-200 dark:border-gray-800 rounded-xl px-4 py-3 focus:outline-none focus:ring-2 focus:ring-[#2f6f57]/50"
                    />
                    
                    <Button
                      type="submit"
                      disabled={submitting}
                      className="w-full h-12 bg-[#2f6f57] text-white hover:bg-[#235844] mt-2 active:scale-95 font-bold rounded-xl shadow-md flex items-center justify-center gap-2 disabled:opacity-60"
                    >
                      {submitting ? (
                        <Loader2 className="w-4 h-4 animate-spin" />
                      ) : (
                        <Send className="w-4 h-4" />
                      )}
                      {submitting ? "Sending Request..." : "Send Request"}
                    </Button>
                  </form>
                </div>
             </div>

          </div>

        </div>

        {/* Trust Badges */}
        <div className="mt-20 pt-10 border-t border-gray-200 dark:border-gray-800 flex flex-wrap justify-center gap-8 md:gap-16 opacity-80">
           <div className="flex items-center gap-2 text-sm font-bold tracking-wider uppercase text-gray-500 dark:text-gray-400">
             <ShieldCheck className="w-5 h-5 text-[#10b981]" /> Secure Data
           </div>
           <div className="flex items-center gap-2 text-sm font-bold tracking-wider uppercase text-gray-500 dark:text-gray-400">
             <HeartHandshake className="w-5 h-5 text-[#10b981]" /> Community Driven
           </div>
           <div className="flex items-center gap-2 text-sm font-bold tracking-wider uppercase text-gray-500 dark:text-gray-400">
             <span className="text-xl">🇮🇳</span> Built for India
           </div>
        </div>

      </div>
    </div>
  );
}
