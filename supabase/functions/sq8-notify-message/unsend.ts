// 0036: unsending a message is an UPDATE of its row (deleted_at set, body
// replaced). It must never push. The live trigger is AFTER INSERT only, so an
// unsend never reaches this function; this is defence in depth in case a
// webhook is ever widened to UPDATE, or a row arrives already unsent.

/// True when the body isn't a new message to announce: an UPDATE or DELETE
/// payload, or a record that's been unsent. A body with no `type` is an
/// INSERT, as the live trigger's always has been.
export function isQuietMessageChange(body: unknown, record: unknown): boolean {
  const type = body && typeof body === "object" ? (body as { type?: unknown }).type : undefined;
  if (type !== undefined && type !== "INSERT") return true;
  if (!record || typeof record !== "object") return false;
  const gone = (record as { deleted_at?: unknown }).deleted_at;
  return gone !== undefined && gone !== null;
}
