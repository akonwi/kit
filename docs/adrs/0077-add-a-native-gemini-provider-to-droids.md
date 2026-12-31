# 0077: Add a native Gemini provider to droids

## Status

Moved to [droids ADR 0013](https://github.com/akonwi/droids/blob/main/docs/adrs/0013-add-a-native-gemini-provider.md) with the runtime
([ADR 0104](./0104-consume-droids-as-an-external-module.md)). The text
as accepted here is at [0077 in Kit commit f2ea6aa8](https://github.com/akonwi/kit/blob/f2ea6aa85281a2b3958f581cce95417329abd790/docs/adrs/0077-add-a-native-gemini-provider-to-droids.md).

## Kit

- **Credentials.** `google` is an API-key provider in `internal/auth`, stored
  with the existing API-key record. The server reads `GEMINI_API_KEY`, then
  `GOOGLE_API_KEY`, before the stored key.
- **Provider list.** The provider list offers "Google Gemini" with API-key
  sign-in. Clients that read the list from the server need no change. The
  terminal client's built-in sign-in list includes Google, and the Mac sign-in
  sheet links to Google AI Studio's key page.
- **Contract.** A model capability's `api` becomes an open vocabulary of
  short lowercase identifiers (`^[a-z][a-z0-9-]{0,63}$`) that clients treat
  as opaque, and Gemini models report `google-interactions`. Released clients
  validate `api` against a closed set and would reject the catalog, so this is
  session protocol 52. Later wire protocols need no protocol change.
  Clients of 0.68 and earlier can't attach to a server that serves Gemini
  models, and the CLI, Mac and iOS clients release together.
- **Google-account sign-in.** Kit does not sign in through Gemini CLI or
  Gemini Code Assist OAuth, because Google forbids third-party use of it.
