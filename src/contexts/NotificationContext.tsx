/**
 * NotificationContext.tsx
 * Single source of truth for all notification state and the ONE Supabase realtime channel.
 * All components must consume notifications via useNotificationContext() — never create
 * their own subscriptions.
 */
import {
  createContext,
  useContext,
  useState,
  useEffect,
  useCallback,
  useRef,
  type ReactNode,
} from "react";
import { supabase, isValidSupabaseId } from "../lib/supabase";
import { ROUTES, normalizeAppRoute } from "../lib/constants";
import { useRealtimeHealth } from "../hooks/useRealtimeHealth";
import { toast } from "sonner";
import { useNavigate } from "react-router-dom";
import { useAuthStore } from "../store";

// ─── Types ──────────────────────────────────────────────────────────────────

export interface Notification {
  id: string;
  user_id: string;
  type: string;
  title: string;
  message: string;
  link: string | null;
  read: boolean;
  created_at: string;
}

interface NotificationContextValue {
  notifications: Notification[];
  unreadCount: number;
  isLoading: boolean;
  error: string | null;
  markAsRead: (id: string) => Promise<void>;
  markAllAsRead: () => Promise<void>;
  refetch: () => Promise<void>;
}

// ─── Context ─────────────────────────────────────────────────────────────────

const NotificationContext = createContext<NotificationContextValue | null>(null);

export function useNotificationContext(): NotificationContextValue {
  const ctx = useContext(NotificationContext);
  if (!ctx) {
    throw new Error("useNotificationContext must be used inside <NotificationProvider>");
  }
  return ctx;
}

// ─── Provider ────────────────────────────────────────────────────────────────

export function NotificationProvider({ children }: { children: ReactNode }) {
  const navigate = useNavigate();
  const navigateRef = useRef(navigate);
  useEffect(() => { navigateRef.current = navigate; }, [navigate]);
  const { user } = useAuthStore();
  const [notifications, setNotifications] = useState<Notification[]>([]);
  const [isLoading, setIsLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);

  // Track the single active channel so we never create duplicates
  const channelRef = useRef<ReturnType<typeof supabase.channel> | null>(null);
  // Guard against out-of-order fetch responses during rapid user switches/refreshes
  const fetchRevisionRef = useRef(0);
  // Connected user preference: suppresses disruptive push/toast popups when push is disabled
  const pushEnabledRef = useRef(true);

  // ── Fetch ──────────────────────────────────────────────────────────────────
  const fetchNotifications = useCallback(async () => {
    const revision = ++fetchRevisionRef.current;
    if (!user || !isValidSupabaseId(user.id)) {
      setNotifications([]);
      setError(null);
      setIsLoading(false);
      pushEnabledRef.current = true;
      return;
    }

    setIsLoading(true);
    setError(null);
    try {
      const [{ data, error: fetchErr }, { data: profilePrefs }] = await Promise.all([
        supabase
          .from("notifications")
          .select("id, user_id, type, title, message, link, read, created_at")
          .eq("user_id", user.id)
          .order("created_at", { ascending: false })
          .limit(50),
        supabase
          .from("profiles")
          .select("notification_preferences")
          .eq("id", user.id)
          .maybeSingle(),
      ]);

      if (fetchRevisionRef.current !== revision) return;

      const prefObj = profilePrefs?.notification_preferences as { push?: unknown } | null;
      if (typeof prefObj?.push === "boolean") {
        pushEnabledRef.current = prefObj.push;
      }

      if (fetchErr) {
        console.error("notifications fetch error:", fetchErr.message);
        setError("Unable to load notifications right now.");
        return;
      }

      setNotifications(data || []);
      setError(null);
    } catch (err) {
      if (fetchRevisionRef.current !== revision) return;
      console.error("notifications fetch threw:", err);
      setError("Unable to load notifications right now.");
    } finally {
      if (fetchRevisionRef.current === revision) {
        setIsLoading(false);
      }
    }
  }, [user]);

  useEffect(() => {
    fetchNotifications();
  }, [fetchNotifications]);

  // ── Single Realtime Subscription ──────────────────────────────────────────
  useEffect(() => {
    // Remove any previous channel first (user changed or component remounted)
    if (channelRef.current) {
      supabase.removeChannel(channelRef.current);
      channelRef.current = null;
    }

    // Guard: validate UUID before subscribing
    if (!user || !isValidSupabaseId(user.id)) {
      setNotifications([]);
      setError(null);
      return;
    }

    try {
      // Deterministic, stable channel name — exactly one per user session
      const channel = supabase.channel(`notifications:${user.id}`);

      channel
        .on(
          "postgres_changes",
          {
            event: "INSERT",
            schema: "public",
            table: "notifications",
            filter: `user_id=eq.${user.id}`,
          },
          (payload) => {
            const newNotif = payload.new as Notification;
            setNotifications((prev) => [newNotif, ...prev.filter(n => n.id !== newNotif.id)].slice(0, 50));
            const targetRoute = normalizeAppRoute(newNotif.link, ROUTES.NOTIFICATIONS);
            if (pushEnabledRef.current) {
              toast(newNotif.title, {
                id: newNotif.id,
                description: newNotif.message,
                action: { label: "View", onClick: () => navigateRef.current(targetRoute) },
              });
              if (typeof Notification !== "undefined" && Notification.permission === "granted") {
                try {
                  new Notification(newNotif.title, { body: newNotif.message });
                } catch {}
              }
            }
          }
        )
        .on(
          "postgres_changes",
          {
            event: "UPDATE",
            schema: "public",
            table: "profiles",
            filter: `id=eq.${user.id}`,
          },
          (payload) => {
            const prefs = (payload.new as { notification_preferences?: { push?: unknown } } | null)?.notification_preferences;
            if (typeof prefs?.push === "boolean") {
              pushEnabledRef.current = prefs.push;
            }
          }
        )
        .on(
          "postgres_changes",
          {
            event: "UPDATE",
            schema: "public",
            table: "notifications",
            filter: `user_id=eq.${user.id}`,
          },
          (payload) => {
            setNotifications((prev) =>
              prev.map((n) =>
                n.id === (payload.new as Notification).id
                  ? (payload.new as Notification)
                  : n
              )
            );
          }
        )
        .on(
          "postgres_changes",
          {
            event: "DELETE",
            schema: "public",
            table: "notifications",
          },
          (payload) => {
            const deletedId = (payload.old as { id?: string } | null)?.id;
            if (!deletedId) return;
            setNotifications((prev) => prev.filter((n) => n.id !== deletedId));
          }
        )
        .subscribe();

      channelRef.current = channel;
    } catch (err) {
      if (import.meta.env.DEV) console.warn("Realtime subscription failed (non-fatal):", err);
    }

    return () => {
      if (channelRef.current) {
        supabase.removeChannel(channelRef.current);
        channelRef.current = null;
      }
    };
  }, [user]);

  useRealtimeHealth(fetchNotifications);

  // ── Mutations ─────────────────────────────────────────────────────────────
  const markAsRead = useCallback(async (id: string) => {
    if (!user || !isValidSupabaseId(user.id)) return;

    let previousReadState: boolean | undefined;
    setNotifications((prev) =>
      prev.map((n) => {
        if (n.id === id) {
          previousReadState = n.read;
          return { ...n, read: true };
        }
        return n;
      })
    );

    try {
      const { error: updateErr } = await supabase
        .from("notifications")
        .update({ read: true })
        .eq("id", id)
        .eq("user_id", user.id);

      if (updateErr) throw updateErr;
    } catch (err) {
      console.error("markAsRead failed:", err);
      setNotifications((prev) =>
        prev.map((n) =>
          n.id === id ? { ...n, read: previousReadState ?? false } : n
        )
      );
      toast.error("Could not mark notification as read.");
    }
  }, [user]);

  const markAllAsRead = useCallback(async () => {
    if (!user || !isValidSupabaseId(user.id)) return;

    const prevReadById = new Map<string, boolean>();
    setNotifications((prev) =>
      prev.map((n) => {
        prevReadById.set(n.id, n.read);
        return { ...n, read: true };
      })
    );

    try {
      const { error: updateErr } = await supabase
        .from("notifications")
        .update({ read: true })
        .eq("user_id", user.id)
        .eq("read", false);

      if (updateErr) throw updateErr;
    } catch (err) {
      console.error("markAllAsRead failed:", err);
      setNotifications((prev) =>
        prev.map((n) =>
          prevReadById.has(n.id) ? { ...n, read: prevReadById.get(n.id)! } : n
        )
      );
      toast.error("Could not mark all notifications as read.");
    }
  }, [user]);

  // ── Value ─────────────────────────────────────────────────────────────────
  const unreadCount = notifications.filter((n) => !n?.read).length;

  return (
    <NotificationContext.Provider
      value={{
        notifications,
        unreadCount,
        isLoading,
        error,
        markAsRead,
        markAllAsRead,
        refetch: fetchNotifications,
      }}
    >
      {children}
    </NotificationContext.Provider>
  );
}
