# App tokens

In **User settings → App tokens**, create a separate named token for each
application. Copy it immediately: only a hash is stored. Keep the token in a
secret store and send it over HTTPS in the `Authorization` header, never in a
URL. For example, with `IC_URL` and `IC_APP_TOKEN` set in your environment:

```sh
curl -H "Authorization: Bearer $IC_APP_TOKEN" "$IC_URL/api/bff/me"
curl -H "Authorization: Bearer $IC_APP_TOKEN" \
     -H 'Accept: application/vnd.api+json' "$IC_URL/api/ash/chat-messages/search?q=hello"
```

Tokens grant the owner's **current API permissions**, including administrative
permissions. There are no configurable scopes. A token authenticates a single
request to `/api/bff` or `/api/ash`; it does not create a browser session and
needs no CSRF token. An explicit `Authorization` header takes precedence over
cookies. Invalid or revoked credentials return `401`, even with a valid cookie.
A temporary lookup failure returns `503`; retry after `Retry-After` seconds.

Session bootstrap, login/logout, password changes and resets, and token
management require browser flows. App tokens are not outlet credentials.

## Revocation and rotation

Tokens do not expire automatically. Signing out or changing the owner's password
does not revoke them. To rotate, create a replacement, update the client, then
revoke the old token in settings. Revocation takes effect on the next request;
other tokens and sessions are unaffected. In-flight work is not cancelled, and
open event streams are checked on reconnect. Deleting the owner removes all
their tokens.

## Management API (browser session only)

Use the usual CSRF header for writes. All operations apply only to the current
user. A summary contains `id` (UUID), `name` and `created_at` (ISO 8601).

- `GET /api/bff/me/app-tokens` → `200` with `app_tokens`, an array of active
  summaries, newest first.
- `POST /api/bff/me/app-tokens` with `{"name":"My script"}` (1–80 characters
  after trimming) → `201` with `app_token` (summary) and `token` (one-time
  secret). An invalid name returns `422`.
- `DELETE /api/bff/me/app-tokens/:id` → `204`, or `404` if the token is absent,
  already revoked or belongs to another user.
