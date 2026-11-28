"use server";

import { refresh } from "next/cache";
import { requireManager } from "@/lib/auth";
import { allow, LIMITS } from "@/lib/rate-limit";
import { getAdminClient } from "@/lib/supabase/admin";

// Online (virtual) visits: owners and managers take one visit off a client's plan after a
// session held online, without a scan. The deduction itself runs in the database
// (record_virtual_visit -> the same rules as a scan, hard rule 5); nothing is counted here.
// Each form carries a requestId, so a double click or retry is still one visit.

export type VirtualVisitState =
  | { status: "idle" }
  | { status: "ok"; ledgerId: number; remaining: number }
  | { status: "duplicate"; remaining: number }
  | { status: "error"; error: string };

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function recordVirtualVisit(
  providerId: string,
  clientId: string,
  _prev: VirtualVisitState,
  formData: FormData,
): Promise<VirtualVisitState> {
  const user = await requireManager(providerId);
  if (!(await allow("scan-user", user.id, LIMITS.scanPerUser))) {
    return { status: "error", error: "Too many check-ins in a short time. Wait a minute and try again." };
  }
  const requestId = String(formData.get("requestId") ?? "");
  const force = formData.get("force") === "1";
  if (!UUID.test(clientId) || !UUID.test(requestId)) return { status: "error", error: "Please refresh the page and try again." };

  const db = getAdminClient();
  const { data, error } = await db
    .rpc("record_virtual_visit", {
      p_provider_id: providerId,
      p_client_id: clientId,
      p_user_id: user.id,
      p_request_id: requestId,
      p_force: force,
    })
    .single<{ result: string; ledger_id: number | null; remaining: number | null }>();
  if (error || !data) {
    console.error("record_virtual_visit failed:", error?.code, error?.message);
    return { status: "error", error: "Couldn't record the visit. Please try again." };
  }

  switch (data.result) {
    case "ok":
      await db.from("audit_log").insert({
        provider_id: providerId,
        actor_id: user.id,
        action: "visit.recorded_online",
        entity: "visit_ledger",
        entity_id: String(data.ledger_id),
        metadata: { client_id: clientId },
      });
      refresh();
      return { status: "ok", ledgerId: data.ledger_id!, remaining: data.remaining ?? 0 };
    case "duplicate_recent":
      return { status: "duplicate", remaining: data.remaining ?? 0 };
    case "no_visits":
      return { status: "error", error: "This client has no visits left. They need a new package first." };
    case "expired":
      return { status: "error", error: "This client's remaining visits have expired." };
    case "unknown_code":
      return { status: "error", error: "This client has no package with this business yet." };
    default:
      console.error("record_virtual_visit returned an unexpected result:", data.result);
      return { status: "error", error: "Couldn't record the visit. Please try again." };
  }
}
