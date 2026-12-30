# Mac first run

Vellum: `Kit/apple/flows/first-run`
([export](../../../design/apple/flows/first-run.json)). On iPhone, start with
[server pairing](servers.md#first-run-and-scanning-iphone-1).

## Providers (01)

- Check **This Mac** in the first empty window on a fresh launch. Never
  cover a restored session, a link destination or an active workspace.
  Only one window owns setup. Discard late results if that window closes
  or moves on. A remote server's credentials don't count as local ones.
- If any local provider has a stored or environment credential, go directly
  to the launcher. Otherwise show **Connect a provider** in place of the
  workspace. Use the Kit wordmark and a centered 460 pt column. At small
  heights or large text sizes let the list scroll, keeping **Not Now**
  reachable. VoiceOver reads the wordmark once as Kit.
- Use the [Providers](settings.md#mac-providers-08) rows in server order.
  **Sign In** begins the only method or opens `ProviderMethodMenu` at the
  button. Escape or clicking outside closes the menu without starting a
  login. Keep focus on that provider. Don't offer a server switcher here.
- **Not Now** opens the launcher without waiting for a check or changing
  server settings. Remember completion on this Mac after skipping, signing
  in or detecting an existing credential. Don't interrupt again on launch,
  activation, reconnect or sign-out. Closing the window alone doesn't count
  as skipping. Further sign-ins live in Settings › Providers.

## Sign-in (02)

- Replace the list in the same column. Share `DeviceLogin`, `BrowserLogin`
  and `KeyLogin` with [Settings](settings.md#mac-sign-in-09), including
  secure entry, pending states and cancellation. Target the local server
  that started the attempt. Returning from a browser keeps that attempt.
- Cancel or Escape returns to the same row and scroll position. On cancel
  or close, stop listening, clear sensitive fields and cancel any pending
  login. Ignore callbacks for previous attempts.
- On success refresh providers and models and open the launcher directly.
  Don't ask for a default model or change one. A model refresh failure
  doesn't undo sign-in. If another client connects while the list is open,
  a successful refresh on activation can also take the user to the launcher.

## Recovery (03)

- Skip placeholders for an immediate result. For a slow check show a
  skeleton in the list's place. A failed check shows the connection error;
  a successful response with no methods explains that separately. **Retry**
  repeats the local check. **Not Now** remains available in all three states.
- On expiry remove the code and link. **Try Again** starts a new attempt
  with the same method. Keep key submission failures by the secure field.
  If the server disconnects mid-login, drop sensitive input, stop the
  attempt and offer Retry or Not Now. Never replay credentials on reconnect.

## Workspace (04)

- Show the [New session launcher](sessions.md#starting-a-session-mac-2).
  With no sessions, keep the server menu and **New session** and show
  “No sessions yet” instead of search and results. Focus New session.
  Neither sign-in nor skipping creates a session.
- Without models, the creation form keeps **Create** disabled. **Sign In…**
  opens Settings › Providers on the form's server, not first run. Keep
  the form and draft intact. Refresh models on return or **Reload**.
  Don't create the session until the person chooses Create.
