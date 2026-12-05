import { useState, useEffect } from "react";
import { useAuthStore } from "../store";
import { supabase, isValidSupabaseId } from "../lib/supabase";
import { API_BASE, ROUTES } from "../lib/constants";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "../components/ui/card";
import { Alert, AlertDescription } from "../components/ui/alert";
import { Button } from "../components/ui/button";
import { Input } from "../components/ui/input";
import { Label } from "../components/ui/label";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "../components/ui/dialog";
import { useTheme } from "../components/ThemeProvider";
import { Moon, Sun, Monitor, Bell, Shield, User, Smartphone, Lock, Trash2, AlertCircle, Loader2 } from "lucide-react";
import { useNavigate } from "react-router-dom";
import { toast } from "sonner";

interface NotificationPrefs {
  email: boolean;
  push: boolean;
}

export default function Settings() {
  const { user, logout } = useAuthStore();
  const { theme, setTheme } = useTheme();
  const navigate = useNavigate();

  // Notification Preferences state (AUD-12)
  const [prefs, setPrefs] = useState<NotificationPrefs>({ email: true, push: true });
  const [prefsLoading, setPrefsLoading] = useState(false);
  const [prefsError, setPrefsError] = useState<string | null>(null);
  const [savingPref, setSavingPref] = useState<keyof NotificationPrefs | null>(null);

  // Change Password modal state (AUD-11)
  const [passwordOpen, setPasswordOpen] = useState(false);
  const [currentPassword, setCurrentPassword] = useState("");
  const [newPassword, setNewPassword] = useState("");
  const [confirmPassword, setConfirmPassword] = useState("");
  const [passwordError, setPasswordError] = useState<string | null>(null);
  const [changingPassword, setChangingPassword] = useState(false);

  // Delete Account modal state (AUD-10)
  const [deleteOpen, setDeleteOpen] = useState(false);
  const [deleteConfirmText, setDeleteConfirmText] = useState("");
  const [deleteError, setDeleteError] = useState<string | null>(null);
  const [deletingAccount, setDeletingAccount] = useState(false);

  useEffect(() => {
    let active = true;
    const loadPreferences = async () => {
      if (!user || !isValidSupabaseId(user.id)) return;
      setPrefsLoading(true);
      setPrefsError(null);
      try {
        const { data, error } = await supabase
          .from("profiles")
          .select("notification_preferences")
          .eq("id", user.id)
          .single();

        if (!active) return;
        if (error) throw error;

        const raw = data?.notification_preferences as Partial<NotificationPrefs> | null;
        setPrefs({
          email: typeof raw?.email === "boolean" ? raw.email : true,
          push: typeof raw?.push === "boolean" ? raw.push : true,
        });
      } catch (err) {
        if (!active) return;
        console.error("[Settings] Failed to load notification preferences:", err);
        setPrefsError("Unable to load saved notification preferences right now.");
      } finally {
        if (active) setPrefsLoading(false);
      }
    };

    void loadPreferences();
    return () => {
      active = false;
    };
  }, [user]);

  const handleTogglePreference = async (key: keyof NotificationPrefs) => {
    if (!user || !isValidSupabaseId(user.id)) {
      toast.error("Please sign in to update notification preferences.");
      return;
    }
    if (savingPref) return;

    const previous = prefs;
    const updated: NotificationPrefs = { ...prefs, [key]: !prefs[key] };
    setPrefs(updated);
    setSavingPref(key);
    setPrefsError(null);

    try {
      const { error } = await supabase
        .from("profiles")
        .update({ notification_preferences: updated })
        .eq("id", user.id);

      if (error) throw error;
      if (key === "push" && updated.push && typeof Notification !== "undefined" && Notification.permission === "default") {
        void Notification.requestPermission().catch(() => {});
      }
      toast.success(
        `${key === "email" ? "Email" : "Push"} notifications ${updated[key] ? "enabled" : "disabled"}.`
      );
    } catch (err) {
      console.error("[Settings] Failed to save preference:", err);
      setPrefs(previous);
      const msg = "Could not save notification preferences. Please try again.";
      setPrefsError(msg);
      toast.error(msg);
    } finally {
      setSavingPref(null);
    }
  };

  const resetPasswordModal = () => {
    setCurrentPassword("");
    setNewPassword("");
    setConfirmPassword("");
    setPasswordError(null);
  };

  const handleChangePassword = async (e: React.FormEvent) => {
    e.preventDefault();
    setPasswordError(null);

    if (!user?.email) {
      setPasswordError("No email address associated with this account.");
      return;
    }
    if (!currentPassword) {
      setPasswordError("Please enter your current password.");
      return;
    }
    if (newPassword.length < 8) {
      setPasswordError("New password must be at least 8 characters long.");
      return;
    }
    if (newPassword === currentPassword) {
      setPasswordError("New password must be different from your current password.");
      return;
    }
    if (newPassword !== confirmPassword) {
      setPasswordError("New password and confirmation do not match.");
      return;
    }

    setChangingPassword(true);
    try {
      const { error: verifyErr } = await supabase.auth.signInWithPassword({
        email: user.email,
        password: currentPassword,
      });

      if (verifyErr) {
        setPasswordError("Current password is incorrect.");
        return;
      }

      const { error: updateErr } = await supabase.auth.updateUser({
        password: newPassword,
      });

      if (updateErr) {
        setPasswordError(updateErr.message || "Unable to update password.");
        return;
      }

      toast.success("Password updated successfully.");
      resetPasswordModal();
      setPasswordOpen(false);
    } catch (err) {
      setPasswordError(err instanceof Error ? err.message : "Failed to change password.");
    } finally {
      setChangingPassword(false);
    }
  };

  const handleDeleteAccount = async (e: React.FormEvent) => {
    e.preventDefault();
    setDeleteError(null);

    if (deleteConfirmText.trim() !== "DELETE") {
      setDeleteError('Type "DELETE" exactly to confirm permanent account removal.');
      return;
    }

    setDeletingAccount(true);
    try {
      const {
        data: { session },
      } = await supabase.auth.getSession();

      if (!session?.access_token) {
        setDeleteError("Your session has expired. Please sign in again to delete your account.");
        return;
      }

      const response = await fetch(`${API_BASE}/account`, {
        method: "DELETE",
        headers: {
          Authorization: `Bearer ${session.access_token}`,
        },
      });

      const payload = (await response.json().catch(() => ({}))) as { error?: string };
      if (!response.ok) {
        const msg = payload.error || "Unable to delete account right now.";
        setDeleteError(msg);
        toast.error(msg);
        return;
      }

      await logout();
      setDeleteOpen(false);
      toast.success("Your account and personal data have been permanently deleted.");
      navigate(ROUTES.HOME, { replace: true });
    } catch (err) {
      const msg = err instanceof Error ? err.message : "Network error while deleting account.";
      setDeleteError(msg);
      toast.error(msg);
    } finally {
      setDeletingAccount(false);
    }
  };

  return (
    <div className="max-w-4xl mx-auto px-4 py-8 space-y-8 animate-fade-in">
      <div>
        <h1 className="text-3xl font-bold tracking-tight">Settings</h1>
        <p className="text-muted-foreground mt-2">Manage your preferences and account settings.</p>
      </div>

      <div className="grid gap-6">
        {/* Profile Settings */}
        <Card>
          <CardHeader>
            <CardTitle className="flex items-center gap-2"><User className="w-5 h-5" /> Profile Settings</CardTitle>
            <CardDescription>Manage your personal information and contact details.</CardDescription>
          </CardHeader>
          <CardContent className="space-y-4">
            <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4 p-4 rounded-lg border border-border bg-muted/20">
              <div>
                <p className="font-medium">{user?.fullName || "User Name"}</p>
                <p className="text-sm text-muted-foreground">{user?.email}</p>
              </div>
              <Button onClick={() => navigate(ROUTES.PROFILE)} variant="outline">Edit Profile</Button>
            </div>
            {(user as any)?.phone && (
              <div className="flex items-center gap-2 text-sm text-muted-foreground">
                <Smartphone className="w-4 h-4" /> {(user as any).phone}
              </div>
            )}
          </CardContent>
        </Card>

        {/* Theme Settings */}
        <Card>
          <CardHeader>
            <CardTitle className="flex items-center gap-2"><Monitor className="w-5 h-5" /> Appearance</CardTitle>
            <CardDescription>Customize the look and feel of the platform.</CardDescription>
          </CardHeader>
          <CardContent>
            <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
              <button
                onClick={() => setTheme("light")}
                className={`flex flex-col items-center gap-3 p-4 rounded-lg border-2 transition-all ${theme === 'light' ? 'border-primary bg-primary/5' : 'border-border hover:border-primary/50 hover:bg-muted/50'}`}
              >
                <div className="p-3 rounded-full bg-orange-100 dark:bg-orange-900/20 text-orange-600 dark:text-orange-400">
                  <Sun className="w-6 h-6" />
                </div>
                <span className="font-medium">Light</span>
              </button>
              <button
                onClick={() => setTheme("dark")}
                className={`flex flex-col items-center gap-3 p-4 rounded-lg border-2 transition-all ${theme === 'dark' ? 'border-primary bg-primary/5' : 'border-border hover:border-primary/50 hover:bg-muted/50'}`}
              >
                <div className="p-3 rounded-full bg-slate-100 dark:bg-slate-800 text-slate-900 dark:text-slate-100">
                  <Moon className="w-6 h-6" />
                </div>
                <span className="font-medium">Dark</span>
              </button>
              <button
                onClick={() => setTheme("system")}
                className={`flex flex-col items-center gap-3 p-4 rounded-lg border-2 transition-all ${theme === 'system' ? 'border-primary bg-primary/5' : 'border-border hover:border-primary/50 hover:bg-muted/50'}`}
              >
                <div className="p-3 rounded-full bg-blue-100 dark:bg-blue-900/20 text-blue-600 dark:text-blue-400">
                  <Monitor className="w-6 h-6" />
                </div>
                <span className="font-medium">System</span>
              </button>
            </div>
          </CardContent>
        </Card>

        {/* Notification Settings */}
        <Card>
          <CardHeader>
            <CardTitle className="flex items-center gap-2"><Bell className="w-5 h-5" /> Notifications</CardTitle>
            <CardDescription>Choose what updates you want to receive.</CardDescription>
          </CardHeader>
          <CardContent className="space-y-4">
            {prefsError && (
              <Alert variant="destructive">
                <AlertCircle className="w-4 h-4" />
                <AlertDescription>{prefsError}</AlertDescription>
              </Alert>
            )}
            <div className="flex items-center justify-between gap-4 p-4 rounded-lg border border-border">
              <div className="space-y-0.5">
                <p className="font-medium">Email Notifications</p>
                <p className="text-sm text-muted-foreground">Receive daily summaries and critical alerts.</p>
              </div>
              <button
                type="button"
                role="switch"
                aria-checked={prefs.email}
                aria-label="Toggle Email Notifications"
                disabled={prefsLoading || savingPref !== null || !user}
                onClick={() => void handleTogglePreference("email")}
                className={`relative inline-flex h-6 w-11 shrink-0 items-center rounded-full border-2 border-transparent transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-50 disabled:cursor-not-allowed ${
                  prefs.email ? "bg-primary" : "bg-muted-foreground/30"
                }`}
              >
                <span
                  className={`pointer-events-none block h-5 w-5 rounded-full bg-white shadow-sm transition-transform ${
                    prefs.email ? "translate-x-5" : "translate-x-0"
                  }`}
                />
              </button>
            </div>
            <div className="flex items-center justify-between gap-4 p-4 rounded-lg border border-border">
              <div className="space-y-0.5">
                <p className="font-medium">Push Notifications</p>
                <p className="text-sm text-muted-foreground">Real-time alerts for reservations and pickups.</p>
              </div>
              <button
                type="button"
                role="switch"
                aria-checked={prefs.push}
                aria-label="Toggle Push Notifications"
                disabled={prefsLoading || savingPref !== null || !user}
                onClick={() => void handleTogglePreference("push")}
                className={`relative inline-flex h-6 w-11 shrink-0 items-center rounded-full border-2 border-transparent transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring disabled:opacity-50 disabled:cursor-not-allowed ${
                  prefs.push ? "bg-primary" : "bg-muted-foreground/30"
                }`}
              >
                <span
                  className={`pointer-events-none block h-5 w-5 rounded-full bg-white shadow-sm transition-transform ${
                    prefs.push ? "translate-x-5" : "translate-x-0"
                  }`}
                />
              </button>
            </div>
          </CardContent>
        </Card>

        {/* Security & Data */}
        <Card>
          <CardHeader>
            <CardTitle className="flex items-center gap-2"><Shield className="w-5 h-5" /> Security & Data</CardTitle>
            <CardDescription>Manage your account security and data privacy.</CardDescription>
          </CardHeader>
          <CardContent className="space-y-4">
            <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3">
              <div>
                <p className="font-medium">Password</p>
                <p className="text-sm text-muted-foreground">Update your password by verifying your current credentials.</p>
              </div>
              <Button
                variant="outline"
                onClick={() => {
                  resetPasswordModal();
                  setPasswordOpen(true);
                }}
                disabled={!user}
                className="w-full sm:w-auto gap-2"
              >
                <Lock className="w-4 h-4" />
                Change Password
              </Button>
            </div>
            <div className="pt-4 border-t border-border mt-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3">
              <div>
                <p className="font-medium text-destructive">Danger Zone</p>
                <p className="text-sm text-muted-foreground">Permanently remove your account, listings, and identity documents.</p>
              </div>
              <Button
                variant="destructive"
                onClick={() => {
                  setDeleteConfirmText("");
                  setDeleteError(null);
                  setDeleteOpen(true);
                }}
                disabled={!user}
                className="w-full sm:w-auto gap-2"
              >
                <Trash2 className="w-4 h-4" />
                Delete Account
              </Button>
            </div>
          </CardContent>
        </Card>

      </div>

      {/* Change Password Dialog (AUD-11) */}
      <Dialog
        open={passwordOpen}
        onOpenChange={(open) => {
          setPasswordOpen(open);
          if (!open) resetPasswordModal();
        }}
      >
        <DialogContent className="sm:max-w-md">
          <DialogHeader>
            <DialogTitle>Change Password</DialogTitle>
            <DialogDescription>
              Verify your current password and choose a new password (minimum 8 characters).
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={(e) => void handleChangePassword(e)} className="space-y-4">
            {passwordError && (
              <Alert variant="destructive">
                <AlertCircle className="w-4 h-4" />
                <AlertDescription>{passwordError}</AlertDescription>
              </Alert>
            )}
            <div className="space-y-1.5">
              <Label htmlFor="current-password">Current Password</Label>
              <Input
                id="current-password"
                type="password"
                autoComplete="current-password"
                value={currentPassword}
                onChange={(e) => setCurrentPassword(e.target.value)}
                required
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="new-password">New Password</Label>
              <Input
                id="new-password"
                type="password"
                autoComplete="new-password"
                minLength={8}
                value={newPassword}
                onChange={(e) => setNewPassword(e.target.value)}
                required
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="confirm-password">Confirm New Password</Label>
              <Input
                id="confirm-password"
                type="password"
                autoComplete="new-password"
                minLength={8}
                value={confirmPassword}
                onChange={(e) => setConfirmPassword(e.target.value)}
                required
              />
            </div>
            <DialogFooter className="gap-2 sm:gap-0">
              <Button
                type="button"
                variant="outline"
                onClick={() => setPasswordOpen(false)}
                disabled={changingPassword}
              >
                Cancel
              </Button>
              <Button type="submit" disabled={changingPassword} className="gap-2">
                {changingPassword && <Loader2 className="w-4 h-4 animate-spin" />}
                Update Password
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      {/* Delete Account Confirmation Dialog (AUD-10) */}
      <Dialog
        open={deleteOpen}
        onOpenChange={(open) => {
          if (!deletingAccount) {
            setDeleteOpen(open);
            if (!open) {
              setDeleteConfirmText("");
              setDeleteError(null);
            }
          }
        }}
      >
        <DialogContent className="sm:max-w-md">
          <DialogHeader>
            <DialogTitle className="text-destructive">Delete Account Permanently</DialogTitle>
            <DialogDescription>
              This action cannot be undone. Your profile, listings, requests, and verification documents will be permanently erased. Active picked-up deliveries must be completed before deletion.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={(e) => void handleDeleteAccount(e)} className="space-y-4">
            {deleteError && (
              <Alert variant="destructive">
                <AlertCircle className="w-4 h-4" />
                <AlertDescription>{deleteError}</AlertDescription>
              </Alert>
            )}
            <div className="space-y-1.5">
              <Label htmlFor="delete-confirm-input">
                Type <span className="font-mono font-bold">DELETE</span> to confirm
              </Label>
              <Input
                id="delete-confirm-input"
                type="text"
                placeholder="DELETE"
                value={deleteConfirmText}
                onChange={(e) => setDeleteConfirmText(e.target.value)}
                autoComplete="off"
                disabled={deletingAccount}
              />
            </div>
            <DialogFooter className="gap-2 sm:gap-0">
              <Button
                type="button"
                variant="outline"
                onClick={() => setDeleteOpen(false)}
                disabled={deletingAccount}
              >
                Cancel
              </Button>
              <Button
                type="submit"
                variant="destructive"
                disabled={deletingAccount || deleteConfirmText.trim() !== "DELETE"}
                className="gap-2"
              >
                {deletingAccount && <Loader2 className="w-4 h-4 animate-spin" />}
                Permanently Delete
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  );
}
