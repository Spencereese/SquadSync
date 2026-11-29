// Photo messages (public.sq8_messages rows with kind = 'photo', files 0034 and
// 0035). Pure helpers, no network. A photo arrives on the existing sq8_messages
// webhook; 0033 already put `kind` in its record. A record without `kind`
// (the webhook before 0033) keeps the plain "New message" banner.
//
// The tap opens the squad chat at the photo message (type squad_message,
// message_id = its id), like any message.

import { squadThreadId } from "./fcm.ts";
import { previewText } from "./thread.ts";

export type PhotoRecord = {
  id: string;
  squad_id: string;
  sender_id: string;
};

export type PhotoContext = {
  kind?: string | null;
  sender_name?: string | null;
  caption?: string | null;
  photo_count?: number | null;
};

export type PhotoBanner = {
  title: string;
  body: string;
};

/// The caption in the banner is cut like a bump's snippet.
export const photoCaptionLimit = 100;

/// A sq8_messages record that says it's a photo. Anything else is not.
export function readPhotoRecord(record: unknown): PhotoRecord | null {
  if (!record || typeof record !== "object") return null;
  const row = record as Record<string, unknown>;
  if (row.kind !== "photo") return null;
  for (const key of ["id", "squad_id", "sender_id"] as const) {
    if (typeof row[key] !== "string" || !(row[key] as string)) return null;
  }
  return {
    id: row.id as string,
    squad_id: row.squad_id as string,
    sender_id: row.sender_id as string,
  };
}

/// "Alex sent a photo", "Alex sent 3 photos", then ": caption" when there is
/// one. The context (read with the service role) supplies the name, the caption
/// and the count; nothing is invented when it's missing.
export function photoBanner(context: PhotoContext | null): PhotoBanner {
  const name = context?.sender_name?.trim() || "Someone";
  const count = typeof context?.photo_count === "number" && context.photo_count > 1
    ? Math.floor(context.photo_count)
    : 1;
  const what = count > 1 ? `sent ${count} photos` : "sent a photo";
  const caption = previewText(context?.caption ?? "", photoCaptionLimit);
  return {
    title: "SquadSync",
    body: caption ? `${name} ${what}: ${caption}` : `${name} ${what}`,
  };
}

function tapData(record: PhotoRecord): Record<string, string> {
  return { type: "squad_message", squad_id: record.squad_id, message_id: record.id };
}

/// Direct APNs body. Threaded with the group's chat; tap fields beside `aps`.
export function buildPhotoApnsPayload(record: PhotoRecord, banner: PhotoBanner): Record<string, unknown> {
  return {
    aps: {
      alert: { title: banner.title, body: banner.body },
      "thread-id": squadThreadId(record.squad_id),
      sound: "default",
    },
    ...tapData(record),
  };
}

export function buildPhotoFcmMessage(input: {
  token: string;
  record: PhotoRecord;
  banner: PhotoBanner;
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
        payload: buildPhotoApnsPayload(input.record, input.banner),
      },
    },
  };
}
