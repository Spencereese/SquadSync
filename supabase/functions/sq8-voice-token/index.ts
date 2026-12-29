// NOT DEPLOYED. Deploying this function needs Spencer's yes (see README.md).
// Mints a short-lived LiveKit access token; LIVEKIT_URL, LIVEKIT_API_KEY and
// LIVEKIT_API_SECRET must be set as function secrets.
import { handle } from "./voice.ts";

Deno.serve((request) =>
  handle(request, {
    env: (name) => Deno.env.get(name),
    fetch: (input, init) => fetch(input, init),
    now: () => Date.now() / 1000,
  })
);
