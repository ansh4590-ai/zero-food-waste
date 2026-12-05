import { useState, useMemo } from "react";
import { AlertOctagon, CheckCircle2, Clock, RefreshCw, ShieldAlert, XCircle } from "lucide-react";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "../ui/card";
import { Button } from "../ui/button";
import { Alert, AlertDescription } from "../ui/alert";
import type { SupportTicketRow, SupportTicketStatus } from "../../hooks/useSupportTickets";

interface SupportTicketsPanelProps {
  tickets: SupportTicketRow[];
  isLoading: boolean;
  updatingId: string | null;
  error: string | null;
  onRefresh: () => void;
  onUpdateStatus: (ticketId: string, nextStatus: SupportTicketStatus) => Promise<void>;
}

const SEVERITY_STYLES: Record<string, string> = {
  critical: "bg-red-500/15 text-red-500 border-red-500/30",
  high: "bg-amber-500/15 text-amber-500 border-amber-500/30",
  normal: "bg-slate-500/15 text-slate-400 border-slate-500/30",
};

const STATUS_STYLES: Record<SupportTicketStatus, string> = {
  open: "bg-blue-500/15 text-blue-400 border-blue-500/30",
  in_review: "bg-violet-500/15 text-violet-400 border-violet-500/30",
  resolved: "bg-emerald-500/15 text-emerald-400 border-emerald-500/30",
  dismissed: "bg-zinc-500/15 text-zinc-400 border-zinc-500/30",
};

export default function SupportTicketsPanel({
  tickets,
  isLoading,
  updatingId,
  error,
  onRefresh,
  onUpdateStatus,
}: SupportTicketsPanelProps) {
  const [statusFilter, setStatusFilter] = useState<"all" | SupportTicketStatus>("all");

  const filtered = useMemo(() => {
    const list = statusFilter === "all" ? tickets : tickets.filter((t) => t.status === statusFilter);
    const rank: Record<string, number> = { critical: 0, high: 1, normal: 2 };
    return [...list].sort((a, b) => {
      if (a.status !== b.status) {
        const sRank: Record<SupportTicketStatus, number> = { open: 0, in_review: 1, resolved: 2, dismissed: 3 };
        return sRank[a.status] - sRank[b.status];
      }
      return (rank[a.severity] ?? 2) - (rank[b.severity] ?? 2);
    });
  }, [tickets, statusFilter]);

  const openCriticalCount = tickets.filter((t) => t.severity === "critical" && t.status === "open").length;
  const openCount = tickets.filter((t) => t.status === "open" || t.status === "in_review").length;

  return (
    <div className="flex-1 md:overflow-y-auto space-y-6">
      <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
        <Card>
          <CardHeader className="pb-2">
            <CardDescription>Open / In Review</CardDescription>
            <CardTitle className="text-2xl">{openCount}</CardTitle>
          </CardHeader>
        </Card>
        <Card>
          <CardHeader className="pb-2">
            <CardDescription>Critical Open Alerts</CardDescription>
            <CardTitle className="text-2xl text-red-500">{openCriticalCount}</CardTitle>
          </CardHeader>
        </Card>
        <Card>
          <CardHeader className="pb-2">
            <CardDescription>Total Logged Reports</CardDescription>
            <CardTitle className="text-2xl">{tickets.length}</CardTitle>
          </CardHeader>
        </Card>
      </div>

      {error && (
        <Alert variant="destructive">
          <AlertOctagon className="w-4 h-4" />
          <AlertDescription>{error}</AlertDescription>
        </Alert>
      )}

      <Card>
        <CardHeader className="flex flex-col sm:flex-row sm:items-center sm:justify-between gap-3">
          <div>
            <CardTitle className="flex items-center gap-2">
              <ShieldAlert className="w-5 h-5 text-red-500" /> Safety &amp; Support Ticket Queue
            </CardTitle>
            <CardDescription>Review abuse complaints, food safety holds, and user support requests.</CardDescription>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            {(["all", "open", "in_review", "resolved", "dismissed"] as const).map((status) => (
              <Button
                key={status}
                size="sm"
                variant={statusFilter === status ? "default" : "outline"}
                onClick={() => setStatusFilter(status)}
              >
                {status === "all" ? "All" : status.replace("_", " ")}
              </Button>
            ))}
            <Button size="sm" variant="ghost" onClick={onRefresh} disabled={isLoading}>
              <RefreshCw className={`w-4 h-4 ${isLoading ? "animate-spin" : ""}`} />
            </Button>
          </div>
        </CardHeader>
        <CardContent className="space-y-4">
          {filtered.length === 0 ? (
            <div className="py-12 text-center text-sm text-muted-foreground border border-dashed border-border rounded-xl">
              {isLoading ? "Loading support tickets..." : "No support or safety tickets match this filter."}
            </div>
          ) : (
            filtered.map((ticket) => (
              <div
                key={ticket.id}
                className="p-4 rounded-xl border border-border bg-card flex flex-col gap-3"
              >
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <div className="flex flex-wrap items-center gap-2">
                    <span className={`text-[11px] font-semibold uppercase px-2.5 py-0.5 rounded-full border ${SEVERITY_STYLES[ticket.severity] || SEVERITY_STYLES.normal}`}>
                      {ticket.severity}
                    </span>
                    <span className={`text-[11px] font-semibold uppercase px-2.5 py-0.5 rounded-full border ${STATUS_STYLES[ticket.status]}`}>
                      {ticket.status.replace("_", " ")}
                    </span>
                    <span className="text-xs font-medium text-muted-foreground">{ticket.category}</span>
                  </div>
                  <span className="text-xs text-muted-foreground">
                    {new Date(ticket.created_at).toLocaleString()}
                  </span>
                </div>

                <div>
                  {ticket.subject && <p className="font-semibold text-sm">{ticket.subject}</p>}
                  <p className="text-sm text-muted-foreground mt-1 whitespace-pre-wrap">{ticket.description}</p>
                  <p className="text-xs text-muted-foreground mt-2 font-mono">
                    From: {ticket.name} ({ticket.email}) · ID: {ticket.id.slice(0, 8)}
                  </p>
                </div>

                <div className="flex flex-wrap gap-2 pt-2 border-t border-border/60">
                  {ticket.status === "open" && (
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={updatingId === ticket.id}
                      onClick={() => void onUpdateStatus(ticket.id, "in_review")}
                      className="gap-1.5"
                    >
                      <Clock className="w-3.5 h-3.5" /> Start Review
                    </Button>
                  )}
                  {(ticket.status === "open" || ticket.status === "in_review") && (
                    <>
                      <Button
                        size="sm"
                        disabled={updatingId === ticket.id}
                        onClick={() => void onUpdateStatus(ticket.id, "resolved")}
                        className="gap-1.5 bg-emerald-600 hover:bg-emerald-700 text-white"
                      >
                        <CheckCircle2 className="w-3.5 h-3.5" /> Resolve
                      </Button>
                      <Button
                        size="sm"
                        variant="ghost"
                        disabled={updatingId === ticket.id}
                        onClick={() => void onUpdateStatus(ticket.id, "dismissed")}
                        className="gap-1.5 text-muted-foreground"
                      >
                        <XCircle className="w-3.5 h-3.5" /> Dismiss
                      </Button>
                    </>
                  )}
                  {(ticket.status === "resolved" || ticket.status === "dismissed") && (
                    <Button
                      size="sm"
                      variant="outline"
                      disabled={updatingId === ticket.id}
                      onClick={() => void onUpdateStatus(ticket.id, "open")}
                    >
                      Reopen Ticket
                    </Button>
                  )}
                </div>
              </div>
            ))
          )}
        </CardContent>
      </Card>
    </div>
  );
}
