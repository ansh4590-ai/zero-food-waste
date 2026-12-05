// @ts-nocheck
// supabase/functions/claim-task/index.ts
// Supabase Edge Function wrapper delegating atomic volunteer task claims to
// `public.claim_volunteer_task(p_request_id UUID, p_volunteer_id UUID)`.

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { corsHeaders } from "../_shared/cors.ts";

const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  try {
    const body = await req.json().catch(() => ({}));
    const rawRequestId = typeof body?.request_id === "string" ? body.request_id.trim() : null;
    const rawTaskId = typeof body?.task_id === "string" ? body.task_id.trim() : null;

    if (!rawRequestId && !rawTaskId) {
      return new Response(
        JSON.stringify({ success: false, error: "request_id or task_id is required" }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    if (
      (rawRequestId && !UUID_REGEX.test(rawRequestId)) ||
      (rawTaskId && !UUID_REGEX.test(rawTaskId))
    ) {
      return new Response(
        JSON.stringify({ success: false, error: "Invalid UUID format" }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const authHeader = req.headers.get("Authorization");
    if (!authHeader?.startsWith("Bearer ")) {
      return new Response(
        JSON.stringify({ success: false, error: "Not authenticated" }),
        { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

    // User-scoped client preserves auth.uid() inside claim_volunteer_task SECURITY DEFINER RPC
    const userClient = createClient(supabaseUrl, supabaseAnonKey, {
      global: { headers: { Authorization: authHeader } },
    });

    const { data: { user }, error: userError } = await userClient.auth.getUser();
    if (userError || !user) {
      return new Response(
        JSON.stringify({ success: false, error: "Invalid session" }),
        { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const adminClient = createClient(supabaseUrl, supabaseServiceKey);
    const { data: profile } = await adminClient
      .from("profiles")
      .select("role, verification_status")
      .eq("id", user.id)
      .single();

    if (!profile || profile.role !== "volunteer") {
      return new Response(
        JSON.stringify({ success: false, error: "Only verified volunteers can claim tasks" }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    if (profile.verification_status !== "approved") {
      return new Response(
        JSON.stringify({ success: false, error: "KYC verification approval is required before claiming tasks" }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    let targetRequestId = rawRequestId;
    if (!targetRequestId && rawTaskId) {
      const { data: taskRow, error: taskErr } = await userClient
        .from("volunteer_tasks")
        .select("request_id")
        .eq("id", rawTaskId)
        .maybeSingle();

      if (taskErr || !taskRow?.request_id) {
        return new Response(
          JSON.stringify({ success: false, error: "Task not found" }),
          { status: 404, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      targetRequestId = taskRow.request_id;
    }

    // Call the current hardened RPC signature using userClient so auth.uid() matches p_volunteer_id
    const { data, error } = await userClient.rpc("claim_volunteer_task", {
      p_request_id: targetRequestId,
      p_volunteer_id: user.id,
    });

    if (error) {
      return new Response(
        JSON.stringify({ success: false, error: error.message }),
        { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    if (!data?.success) {
      return new Response(
        JSON.stringify({ success: false, error: data?.error || "Could not claim task" }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    return new Response(
      JSON.stringify(data),
      { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (err: any) {
    return new Response(
      JSON.stringify({ success: false, error: err?.message || "Internal error" }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});
