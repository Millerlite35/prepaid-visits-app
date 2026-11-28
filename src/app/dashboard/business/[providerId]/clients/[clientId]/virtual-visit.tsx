"use client";

import { useActionState, useState, useTransition } from "react";
import { useRouter } from "next/navigation";
import { Notice, buttonClass } from "@/components/ui";
import { undoCheckIn } from "../../scan/actions";
import type { VirtualVisitState } from "./visit-actions";

type Action = (prev: VirtualVisitState, formData: FormData) => Promise<VirtualVisitState>;

// "Record online visit": takes one visit off for a session held online (no scan).
// Asks first, then shows the new balance with an Undo, like the scanner does.
export function VirtualVisit({
  action,
  providerId,
  one,
  many,
  disabled,
}: {
  action: Action;
  providerId: string;
  one: string;
  many: string;
  disabled: boolean;
}) {
  const router = useRouter();
  const [asking, setAsking] = useState(false);
  const [state, formAction, pending] = useActionState<VirtualVisitState, FormData>(async (prev, fd) => {
    const result = await action(prev, fd);
    // "recorded 2 minutes ago" keeps the question open so they can confirm again
    setAsking(result.status === "duplicate");
    return result;
  }, { status: "idle" });
  // one id per attempt: a double click or retry of the same attempt is still one visit
  const [requestId, setRequestId] = useState(() => crypto.randomUUID());
  const [undone, setUndone] = useState<{ ledgerId: number; text: string } | null>(null);
  const [undoing, startUndo] = useTransition();

  const left = (n: number) => `${n} ${n === 1 ? one : many} left.`;

  function startOver() {
    setRequestId(crypto.randomUUID());
    setUndone(null);
    setAsking(true);
  }

  function undo(ledgerId: number) {
    startUndo(async () => {
      const r = await undoCheckIn(providerId, ledgerId);
      setUndone({ ledgerId, text: r.ok ? `Undone. ${left(r.remaining)}` : r.error });
      router.refresh();
    });
  }

  if (asking) {
    const duplicate = state.status === "duplicate";
    return (
      <form action={formAction} className="space-y-3">
        <input type="hidden" name="requestId" value={requestId} />
        {duplicate && <input type="hidden" name="force" value="1" />}
        <p className="text-sm text-ink">
          {duplicate
            ? `A ${one} was already taken off in the last 2 minutes. Take off another one?`
            : `Take 1 ${one} off for a session held online?`}
        </p>
        <div className="flex flex-wrap gap-3">
          <button type="submit" disabled={pending} className={buttonClass("primary", "sm")}>
            {pending ? "Recording…" : `Yes, take off 1 ${one}`}
          </button>
          <button type="button" onClick={() => setAsking(false)} disabled={pending} className={buttonClass("ghost", "sm")}>
            Cancel
          </button>
        </div>
      </form>
    );
  }

  if (state.status === "ok") {
    const wasUndone = undone?.ledgerId === state.ledgerId;
    return (
      <div className="space-y-3">
        {wasUndone ? (
          <p className="text-sm text-ink-muted">{undone.text}</p>
        ) : (
          <Notice tone="success">
            <span>
              Online {one} recorded. {left(state.remaining)}{" "}
              <button type="button" onClick={() => undo(state.ledgerId)} disabled={undoing} className="font-medium underline">
                {undoing ? "Undoing…" : "Undo"}
              </button>
            </span>
          </Notice>
        )}
        <button type="button" onClick={startOver} className={buttonClass("secondary", "sm")}>
          Record another online {one}
        </button>
      </div>
    );
  }

  return (
    <div>
      <button type="button" onClick={startOver} disabled={disabled} className={buttonClass("secondary")}>
        Record online {one}
      </button>
      {state.status === "error" && (
        <p role="alert" className="mt-2 text-sm text-danger">
          {state.error}
        </p>
      )}
    </div>
  );
}
