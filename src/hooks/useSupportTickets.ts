import { useState, useEffect, useCallback } from "react";
import { toast } from "sonner";
import { supabase } from "../lib/supabase";

export type SupportTicketStatus = "open" | "in_review" | "resolved" | "dismissed";
export type SupportTicketSeverity = "normal" | "high" | "critical";

export interface SupportTicketRow {
  id: string;
  user_id: string | null;
  name: string;
  email: string;
  category: string;
  severity: SupportTicketSeverity;
  subject: string;
  description: string;
  status: SupportTicketStatus;
  created_at: string;
  updated_at: string;
}

export function useSupportTickets(enabled: boolean) {
  const [tickets, setTickets] = useState<SupportTicketRow[]>([]);
  const [isLoading, setIsLoading] = useState(false);
  const [updatingId, setUpdatingId] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const fetchTickets = useCallback(async () => {
    setIsLoading(true);
    setError(null);
    try {
      const { data, error: fetchErr } = await supabase
        .from("support_tickets")
        .select("id, user_id, name, email, category, severity, subject, description, status, created_at, updated_at")
        .order("created_at", { ascending: false })
        .limit(100);

      if (fetchErr) throw fetchErr;
      setTickets((data as SupportTicketRow[]) || []);
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : "Failed to load support tickets.";
      setError(msg);
      toast.error(msg);
    } finally {
      setIsLoading(false);
    }
  }, []);

  useEffect(() => {
    if (!enabled) return;
    void fetchTickets();
  }, [enabled, fetchTickets]);

  const updateTicketStatus = useCallback(
    async (ticketId: string, nextStatus: SupportTicketStatus) => {
      if (updatingId) return;
      setUpdatingId(ticketId);
      const nowIso = new Date().toISOString();
      try {
        const { error: updateErr } = await supabase
          .from("support_tickets")
          .update({ status: nextStatus, updated_at: nowIso })
          .eq("id", ticketId);

        if (updateErr) throw updateErr;

        setTickets((prev) =>
          prev.map((t) => (t.id === ticketId ? { ...t, status: nextStatus, updated_at: nowIso } : t))
        );
        toast.success(`Ticket moved to ${nextStatus.replace("_", " ")}.`);
      } catch (err: unknown) {
        toast.error(err instanceof Error ? err.message : "Failed to update ticket status.");
      } finally {
        setUpdatingId(null);
      }
    },
    [updatingId]
  );

  return {
    tickets,
    isLoading,
    updatingId,
    error,
    refreshTickets: fetchTickets,
    updateTicketStatus,
  };
}
