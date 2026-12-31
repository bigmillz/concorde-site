# flyconcordefly.com

The Concorde product site — ConcordeAI, ConcordeVPN and ConcordeGo.
One hand-written `index.html`, no build step. *Fly Concorde, Fly.*

The release data (versions, dates, download URLs, release notes) is
generated into the marked blocks inside `index.html` by
`tools/sync-releases.py`, which the apps' release scripts and the "Sync
releases" GitHub Action run; the notes are summarized by Claude in that
Action. ConcordeGo's card is hand-written except its release notes, which
are made the same way from the commits behind the build
go.flyconcordefly.com is running. See [tools/README.md](tools/README.md#release-notes), including the
one-time `ANTHROPIC_API_KEY` secret.
ConcordeVPN downloads come from the public
[concordevpn2-releases](https://github.com/bigmillz/concordevpn2-releases)
mirror — new VPN builds must be mirrored there.

## The contact form

The Feedback form in the About section posts to `/api/contact` in
`worker.js`, which checks a Cloudflare Turnstile token and then mails the
message through Email Routing. Until all four steps below are done the
Worker strips the form from the page and the endpoint answers 503:

1. Enable Email Routing for flyconcordefly.com: account-level
   **Compute > Email Service > Email Routing > Onboard Domain** (it is no
   longer under the domain's own Email menu).
2. Verify the destination address: same place, **Destination Addresses**.
3. Create a Turnstile widget (**Turnstile > Add widget**): Managed mode,
   hostname `flyconcordefly.com`.
4. Add the Worker secrets `CONTACT_TO` (the verified address),
   `TURNSTILE_SITEKEY` and `TURNSTILE_SECRET` (both from the widget):
   **Workers & Pages > concorde-site > Settings > Variables and Secrets >
   Add**, type **Secret**.

The `send_email` binding `CONTACT` is already in `wrangler.jsonc`, with no
address: this repo is public, so the address lives only in the secret.
Deleting any one of the three secrets takes the form down. Rejected checks
are logged as `contact: turnstile rejected` with Cloudflare's error codes,
and Cloudflare-side failures as `contact: siteverify failed` or
`contact: siteverify unreachable`; neither the token nor the visitor's
address is logged.
