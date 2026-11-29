// Bumps (public.sq8_messages rows with kind = 'bump', file 0032). Pure helpers,
// no network. A bump arrives on the existing sq8_messages webhook; 0033 adds
// `kind` and `bump_of_id` to its record. A record without `kind` (the webhook
// before 0033) or with kind 'text' keeps the plain squad-message path exactly
// as it was.
//
// The tap opens the squad chat at the bump card itself (type squad_message,
// message_id = the bump's id), which is the newest message; tapping the card
// then jumps to the original in the app.

import { squadThreadId } from "./fcm.ts";
import { previewText } from "./thread.ts";

export type BumpRecord = {
  id: string;
  squad_id: string;
  sender_id: string;
  bump_of_id: string | null;
};

export type BumpContext = {
  kind?: string | null;
  bumper_name?: string | null;
  original_body?: string | null;
};

export type BumpBanner = {
  title: string;
  body: string;
};

/// The banner's snippet of the original is shorter than a side-thread preview,
/// so "Name bumped a message: …" still fits a lock-screen line or two.
export const bumpPreviewLimit = 100;

/// A sq8_messages record that says it's a bump. Anything else (no kind, 'text',
/// an unknown kind) is not, so the old path is untouched.
export function readBumpRecord(record: unknown): BumpRecord | null {
  if (!record || typeof record !== "object") return null;
  const row = record as Record<string, unknown>;
  if (row.kind !== "bump") return null;
  for (const key of ["id", "squad_id", "sender_id"] as const) {
    if (typeof row[key] !== "string" || !(row[key] as string)) return null;
  }
  return {
    id: row.id as string,
    squad_id: row.squad_id as string,
    sender_id: row.sender_id as string,
    bump_of_id: typeof row.bump_of_id === "string" && row.bump_of_id ? row.bump_of_id : null,
  };
}

/// "Alex bumped a message: Who's on tonight?". The context (read with the
/// service role) supplies the name and the original's text; nothing is
/// invented when either is missing.
export function bumpBanner(context: BumpContext | null): BumpBanner {
  const name = context?.bumper_name?.trim() || "Someone";
  const snippet = previewText(context?.original_body ?? "", bumpPreviewLimit);
  return {
    title: "SquadSync",
    body: snippet ? `${name} bumped a message: ${snippet}` : `${name} bumped a message`,
  };
}

function tapData(record: BumpRecord): Record<string, string> {
  return { type: "squad_message", squad_id: record.squad_id, message_id: record.id };
}

/// Direct APNs body. Threaded with the group's chat; tap fields beside `aps`.
export function buildBumpApnsPayload(record: BumpRecord, banner: BumpBanner): Record<string, unknown> {
  return {
    aps: {
      alert: { title: banner.title, body: banner.body },
      "thread-id": squadThreadId(record.squad_id),
      sound: "default",
    },
    ...tapData(record),
  };
}

export function buildBumpFcmMessage(input: {
  token: string;
  record: BumpRecord;
  banner: BumpBanner;
}): { message: Record<string, unknown> } {
  const thread = squadThreadId(input.record.squad_id);
  return {
    message: {
      token: input.token,
      data: tapData(input.record),
      notification: { title: input.banner.title, body: input.banner.body },
      android: {
        collapse_key: thread,
        priority: "HIGH",
        notification: { tag: thread },
      },
      apns: {
        headers: {
          "apns-collapse-id": thread,
          "apns-priority": "10",
          "apns-push-type": "alert",
        },
        payload: buildBumpApnsPayload(input.record, input.banner),
      },
    },
  };
}
